import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:get_it/get_it.dart';

import 'package:gopady/constant/baseurl.dart';
import 'package:gopady/core/common/app/current_user_provider.dart';
import 'package:gopady/core/helpers/cache_helper.dart';
import 'package:gopady/core/router/app_router.dart' show appRouter;
import 'package:gopady/core/router/app_routes.dart';
import 'package:gopady/core/services/dio_interceptor.dart';
import 'package:gopady/core/services/fcm_service.dart';
import 'package:gopady/core/services/realtime_service.dart';
import 'package:gopady/src/auth/repositories/auth_repository.dart';
import 'package:gopady/core/utils/app_logger.dart';
import 'package:gopady/core/utils/location_helper.dart';
import 'package:gopady/src/auth/viewmodels/auth_state.dart';
import 'package:gopady/src/auth/viewmodels/auth_viewmodel.dart';

class AppInitializer {
  static final _sl = GetIt.instance;

  static Future<void> initialize() async {
    await _initCriticalServices();
  }

  static Future<void> initializeRemaining() async {
    // Location is asked for at launch — the app is built around "near you" —
    // but never awaited: a cold GPS fix can take 20s and must not hold up the
    // push wiring below. Screens that need it share the in-flight fix.
    unawaited(_fetchStartupLocation());
    // Push-notification wiring and restored-session registration — do NOT
    // block splash. Notifications are asked for after login/signup, not here.
    // Each step is best-effort: a failure here (e.g. no APNS token yet on the
    // iOS Simulator) must not prevent the steps that follow from running.
    // Subscribed before FCM init so a late-arriving iOS token isn't missed.
    FcmService.onTokenRefresh.listen((_) => _registerDeviceTokenIfSessionRestored());
    try {
      await FcmService.initialize();
    } catch (e, s) {
      appLogger.e('[AppInitializer] FcmService.initialize failed', error: e, stackTrace: s);
    }
    await _registerDeviceTokenIfSessionRestored();
    await _connectRealtimeIfSessionRestored();
  }

  /// Asks for location permission and takes the first fix at launch, cached on
  /// [LocationHelper] so the home screens and the nearby search reuse it.
  /// Best-effort: a denial or a missed fix just leaves the cache empty, and
  /// each screen retries when it needs the location.
  static Future<void> _fetchStartupLocation() async {
    try {
      final result = await LocationHelper.current(
        timeLimit: const Duration(seconds: 20),
      );
      appLogger.i(
        '[AppInitializer] Startup location — status: ${result.status.name}, '
        'address: ${result.address}',
      );
    } catch (e, s) {
      appLogger.e(
        '[AppInitializer] Startup location failed',
        error: e,
        stackTrace: s,
      );
    }
  }

  /// Registers the FCM device token for a session already restored from
  /// secure storage in [_initCriticalServices] (a returning user reopening
  /// the app) — so it's registered before their home screen mounts instead
  /// of from the home screen's own `initState`. A fresh login/signup
  /// registers its own token from [AuthViewmodel.login] instead, since no
  /// session exists yet when this runs.
  static Future<void> _registerDeviceTokenIfSessionRestored() async {
    final authViewmodel = _sl<AuthViewmodel>();
    if (authViewmodel.state is LoggedIn) {
      await authViewmodel.registerDeviceToken();
    }
  }

  /// Connects the realtime (Reverb) session for a session already restored
  /// from secure storage — same shape as [_registerDeviceTokenIfSessionRestored].
  /// A fresh login/signup connects its own realtime session instead, from
  /// [AuthViewmodel.login], since no session exists yet when this runs.
  static Future<void> _connectRealtimeIfSessionRestored() async {
    final authViewmodel = _sl<AuthViewmodel>();
    if (authViewmodel.state is LoggedIn) {
      try {
        await _sl<RealtimeService>().connect();
      } catch (e, s) {
        appLogger.e('[AppInitializer] RealtimeService.connect failed', error: e, stackTrace: s);
      }
    }
  }

  static Future<void> _initCriticalServices() async {
    // 1. Secure storage — single storage for all sensitive data
    if (!_sl.isRegistered<FlutterSecureStorage>()) {
      _sl.registerSingleton<FlutterSecureStorage>(
        const FlutterSecureStorage(),
      );
    }

    // 2. CacheHelper — all sensitive keys go through FlutterSecureStorage
    if (!_sl.isRegistered<CacheHelper>()) {
      _sl.registerSingleton<CacheHelper>(
        CacheHelper(secureStorage: _sl()),
      );
    }

    // 3. Warm the in-memory Cache singleton from secure storage so the
    //    DioInterceptor can inject the token on the very first request.
    await _sl<CacheHelper>().getSessionToken();
    await _sl<CacheHelper>().getUserId();

    // 4. Dio singleton with DioInterceptor
    if (!_sl.isRegistered<Dio>()) {
      _sl.registerSingleton<Dio>(_configureDio());
    }

    // 5. CurrentUserProvider — single source of truth for the logged-in user
    if (!_sl.isRegistered<CurrentUserProvider>()) {
      _sl.registerSingleton<CurrentUserProvider>(CurrentUserProvider());
    }

    // 6. AuthRepository
    if (!_sl.isRegistered<AuthRepository>()) {
      _sl.registerSingleton<AuthRepository>(
        AuthRepository(client: _sl(), cacheHelper: _sl()),
      );
    }

    // 7. AuthViewmodel
    if (!_sl.isRegistered<AuthViewmodel>()) {
      _sl.registerSingleton<AuthViewmodel>(
        AuthViewmodel(
          repository: _sl(),
          currentUserProvider: _sl(),
          realtimeService: _sl(),
        ),
      );
    }

    // 8. Restore session — re-fetch user profile if token + userId are present
    await _sl<AuthViewmodel>().restoreSession();
  }

  /// Every role lands on login once the backend rejects the session.
  static Future<void> _onSessionExpired() async {
    if (await _sl<AuthViewmodel>().handleSessionExpired()) {
      appRouter.go(AppRoutes.login);
    }
  }

  static Dio _configureDio() {
    final dio = Dio(
      BaseOptions(
        baseUrl: BASEURL,
        connectTimeout: const Duration(seconds: 30),
        receiveTimeout: const Duration(seconds: 30),
        contentType: 'application/json',
      ),
    );
    dio.interceptors.add(DioInterceptor(
      cacheHelper: _sl<CacheHelper>(),
      dio: dio,
      // Resolved lazily — AuthViewmodel is registered after Dio.
      onSessionExpired: _onSessionExpired,
    ));
    if (kDebugMode) {
      // requestBody/responseBody are disabled — DioInterceptor already logs
      // request/response bodies with auth-endpoint redaction applied.
      // Enabling them here would print raw credentials (password, tokens) to
      // the device log via LogInterceptor's own unredacted output.
      dio.interceptors.add(
        LogInterceptor(
          requestBody: false,
          responseBody: false,
          requestHeader: false,
          responseHeader: false,
          logPrint: (o) => appLogger.d(o.toString()),
        ),
      );
    }
    return dio;
  }
}
