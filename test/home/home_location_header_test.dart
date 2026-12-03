import 'dart:async';

import 'package:dartz/dartz.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:provider/provider.dart';

import 'package:gopady/core/common/app/current_user_provider.dart';
import 'package:gopady/core/utils/location_helper.dart';
import 'package:gopady/core/utils/typedefs.dart';
import 'package:gopady/presentation/home/widgets/home_discovery_tab.dart';
import 'package:gopady/src/home/models/ads_banner.dart';
import 'package:gopady/src/home/models/category.dart';
import 'package:gopady/src/home/repositories/home_repository.dart';
import 'package:gopady/src/home/viewmodel/home_discovery_viewmodel.dart';
import 'package:gopady/src/notification/repository/notification_repository.dart';
import 'package:gopady/src/notification/viewmodel/notification_viewmodel.dart';
import 'package:gopady/src/restaurant/models/restaurant.dart';
import 'package:gopady/src/restaurant/repositories/restaurant_repository.dart';

class _Home extends Fake implements HomeRepository {
  @override
  ResultFuture<AdBannerModel> getHomePageBanners() async =>
      const Right(AdBannerModel(banners: [], total: 0));

  @override
  ResultFuture<List<Category>> getCategories() async => const Right([]);
}

class _Restaurants extends Fake implements RestaurantRepository {
  int nearbyCalls = 0;

  @override
  Future<RestaurantPage> getRestaurantsPaged({
    String? category,
    int page = 1,
    int limit = 20,
  }) async =>
      const RestaurantPage(restaurants: [], page: 1, totalPages: 1, total: 0);

  @override
  Future<List<Restaurant>> getNearbyRestaurants({
    double? radius,
    String? search,
    int? businessTypeId,
    String? category,
    bool? isOpen,
    int perPage = 20,
  }) async {
    nearbyCalls++;
    return const [];
  }
}

class _Notifications extends Fake implements NotificationRepository {}

Position _position() => Position(
      longitude: -0.19,
      latitude: 5.6,
      timestamp: DateTime(2026),
      accuracy: 1,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
    );

LocationResult _fix(String address) => LocationResult(
      status: LocationStatus.success,
      position: _position(),
      address: address,
    );

LocationResult _miss(LocationStatus status) => LocationResult(
      status: status,
      position: null,
      address: 'Location unavailable',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final originalAcquire = LocationHelper.acquire;
  late _Restaurants restaurants;
  var acquisitions = 0;
  final settingsCalls = <String>[];

  /// Answers each acquisition from [script] in order, repeating the last one.
  void script(List<FutureOr<LocationResult> Function()> steps) {
    LocationHelper.acquire = (_) async {
      final step = steps[acquisitions.clamp(0, steps.length - 1)];
      acquisitions++;
      return step();
    };
  }

  Future<void> pumpTab(WidgetTester tester) async {
    tester.view
      ..physicalSize = const Size(1080, 2340)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);

    // Tests draw text in a square placeholder font that is far wider than the
    // real one, so rows that fit on a device (e.g. "Popular Near You" next to
    // "See all") overflow here. Only that is ignored; every other error fails.
    final onError = FlutterError.onError;
    FlutterError.onError = (details) {
      if (details.exceptionAsString().contains('A RenderFlex overflowed')) {
        return;
      }
      onError?.call(details);
    };
    addTearDown(() => FlutterError.onError = onError);

    final session = CurrentUserProvider();
    final home = HomeDiscoveryViewModel(
      restaurantRepository: restaurants,
      homeRepository: _Home(),
    );
    final notifications = NotificationViewmodel(
      repository: _Notifications(),
      session: session,
    );
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: session),
          ChangeNotifierProvider.value(value: home),
          ChangeNotifierProvider.value(value: notifications),
        ],
        child: const MaterialApp(home: Scaffold(body: HomeDiscoveryTab())),
      ),
    );
    await settle(tester);
    addTearDown(() {
      home.dispose();
      notifications.dispose();
      session.dispose();
    });
  }

  setUp(() {
    acquisitions = 0;
    settingsCalls.clear();
    restaurants = _Restaurants();
    LocationHelper.cachedResult = null;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/geolocator'),
      (call) async {
        if (call.method == 'openAppSettings' ||
            call.method == 'openLocationSettings') {
          settingsCalls.add(call.method);
          return true;
        }
        return null; // getLastKnownPosition: no cached fix on this device
      },
    );
  });

  tearDown(() {
    LocationHelper.acquire = originalAcquire;
    LocationHelper.cachedResult = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/geolocator'),
      null,
    );
  });

  tabTest('shows the address once the fix arrives', (tester) async {
    script([() => _fix('Osu, Accra')]);
    await pumpTab(tester);

    expect(find.text('Osu, Accra'), findsOneWidget);
    expect(find.textContaining('Tap to enable'), findsNothing);
  });

  tabTest('denied: says how to fix it, and tapping asks again and '
      'rebuilds nearby with the new location', (tester) async {
    script([() => _miss(LocationStatus.permissionDenied), () => _fix('Osu, Accra')]);
    await pumpTab(tester);

    expect(find.text('Location unavailable · Tap to enable'), findsOneWidget);
    final nearbyBefore = restaurants.nearbyCalls;

    await tester.tap(find.textContaining('Tap to enable'));
    await settle(tester);

    expect(find.text('Osu, Accra'), findsOneWidget);
    expect(restaurants.nearbyCalls, greaterThan(nearbyBefore));
  });

  tabTest('denied for good: tapping opens the app settings',
      (tester) async {
    script([() => _miss(LocationStatus.permissionDeniedForever)]);
    await pumpTab(tester);

    await tester.tap(find.textContaining('Tap to enable'));
    await settle(tester);

    expect(settingsCalls, ['openAppSettings']);
    expect(acquisitions, 1, reason: 'asking again would be pointless');
  });

  tabTest('location services off: tapping opens the location settings',
      (tester) async {
    script([() => _miss(LocationStatus.serviceDisabled)]);
    await pumpTab(tester);

    await tester.tap(find.textContaining('Tap to enable'));
    await settle(tester);

    expect(settingsCalls, ['openLocationSettings']);
  });

  tabTest('a missed fix is retried when the app comes back to the '
      'foreground', (tester) async {
    script([() => _miss(LocationStatus.timeout), () => _fix('Osu, Accra')]);
    await pumpTab(tester);
    expect(find.text('Location unavailable'), findsOneWidget);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle(tester);

    expect(find.text('Osu, Accra'), findsOneWidget);
    expect(acquisitions, 2);
  });

  tabTest('a good fix is not re-fetched on every resume', (tester) async {
    script([() => _fix('Osu, Accra')]);
    await pumpTab(tester);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle(tester);

    expect(acquisitions, 1);
  });

  tabTest('resuming while a fetch is in flight (the permission dialog '
      'closing) does not start a second one', (tester) async {
    final gate = Completer<LocationResult>();
    script([() => gate.future]);
    await pumpTab(tester);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle(tester);
    expect(acquisitions, 1);

    gate.complete(_fix('Osu, Accra'));
    await settle(tester);

    expect(find.text('Osu, Accra'), findsOneWidget);
    expect(acquisitions, 1);
  });
}

/// The tab keeps looping shimmer animations, so `pumpAndSettle` never ends —
/// pump enough short frames for the awaited futures to resolve instead.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// The tab schedules a 4s banner timer, and the framework fails a test that
/// ends with a timer pending — so unmount and let it drain inside the body.
void tabTest(
  String description,
  Future<void> Function(WidgetTester tester) body,
) {
  testWidgets(description, (tester) async {
    await body(tester);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });
}
