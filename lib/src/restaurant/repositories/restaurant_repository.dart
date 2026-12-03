import 'package:dio/dio.dart';
import 'package:gopady/core/network/api_endpoints.dart';
import 'package:gopady/core/utils/app_logger.dart';
import 'package:gopady/core/utils/location_helper.dart';
import 'package:gopady/src/restaurant/models/menu_item.dart';
import 'package:gopady/src/restaurant/models/restaurant.dart';

class RestaurantPage {
  final List<Restaurant> restaurants;
  final int page;
  final int totalPages;
  final int total;

  const RestaurantPage({
    required this.restaurants,
    required this.page,
    required this.totalPages,
    required this.total,
  });

  bool get hasMore => page < totalPages;
}

class RestaurantRepository {
  const RestaurantRepository({required Dio client}) : _client = client;

  final Dio _client;

  /// All active restaurants, optionally filtered by [category].
  Future<List<Restaurant>> getRestaurants({String? category}) async {
    final result = await getRestaurantsPaged(category: category, page: 1);
    return result.restaurants;
  }

  /// Paginated restaurant list with meta (page, totalPages, total).
  Future<RestaurantPage> getRestaurantsPaged({
    String? category,
    int page = 1,
    int limit = 20,
  }) async {
    appLogger.d(
      'RestaurantRepository.getRestaurantsPaged → category=${category ?? 'all'} page=$page',
    );
    try {
      final params = <String, dynamic>{'page': page, 'limit': limit};
      if (category != null && category.toLowerCase() != 'all') {
        params['category'] = category.toLowerCase().replaceAll(' ', '-');
      }

      final response = await _client.get(
        ApiEndpoints.vendors,
        queryParameters: params,
      );

      final (list, meta) = _extractPagedList(response);
      final restaurants = list
          .map((e) => Restaurant.fromJson(e as Map<String, dynamic>))
          .toList();

      final currentPage =
          (meta['current_page'] ?? meta['page']) as num? ?? page;
      final lastPage = (meta['last_page'] ?? meta['totalPages']) as num? ?? 1;
      final total = meta['total'] as num? ?? restaurants.length;

      appLogger.i(
        'RestaurantRepository.getRestaurantsPaged → ${restaurants.length} items '
        '(page $currentPage/$lastPage, total $total)',
      );

      return RestaurantPage(
        restaurants: restaurants,
        page: currentPage.toInt(),
        totalPages: lastPage.toInt(),
        total: total.toInt(),
      );
    } on DioException catch (e) {
      appLogger.e(
        'RestaurantRepository.getRestaurantsPaged → DioException',
        error: e,
      );
      rethrow;
    } catch (e, s) {
      appLogger.e(
        'RestaurantRepository.getRestaurantsPaged → error',
        error: e,
        stackTrace: s,
      );
      rethrow;
    }
  }

  /// Featured / promoted restaurants for the home banner.
  Future<List<Restaurant>> getFeaturedRestaurants() async {
    appLogger.d('RestaurantRepository.getFeaturedRestaurants → initiated');
    try {
      final response = await _client.get(ApiEndpoints.vendorsFeatured);
      final (list, _) = _extractPagedList(response);
      final restaurants = list
          .map((e) => Restaurant.fromJson(e as Map<String, dynamic>))
          .toList();
      appLogger.i(
        'RestaurantRepository.getFeaturedRestaurants → ${restaurants.length} items',
      );
      return restaurants;
    } on DioException catch (e) {
      appLogger.e(
        'RestaurantRepository.getFeaturedRestaurants → DioException',
        error: e,
      );
      rethrow;
    } catch (e, s) {
      appLogger.e(
        'RestaurantRepository.getFeaturedRestaurants → error',
        error: e,
        stackTrace: s,
      );
      rethrow;
    }
  }

  /// Restaurants near the user's current location.
  ///
  /// Mirrors `GET /vendors/nearby`'s query contract:
  ///   - [radius] km, 0.1–100 (server default applies when omitted).
  ///   - [search] free-text vendor search, max 255 chars.
  ///   - [businessTypeId] must reference an existing `business_types.id`.
  ///   - [category] vendor category slug/name.
  ///   - [isOpen] filters to currently-open vendors only.
  ///   - [perPage] page size, 1–100 (defaults to 20).
  Future<List<Restaurant>> getNearbyRestaurants({
    double? radius,
    String? search,
    int? businessTypeId,
    String? category,
    bool? isOpen,
    int perPage = 20,
  }) async {
    appLogger.d('RestaurantRepository.getNearbyRestaurants → initiated');
    try {
      // The shared fix, not a fresh acquisition per call: it joins the launch
      // fetch still in flight instead of racing it on its own 10s limit, which
      // a cold GPS start can miss and silently fall back to open vendors.
      final location = await LocationHelper.current();
      final position = location.position;
      if (position == null) {
        appLogger.w(
          'RestaurantRepository.getNearbyRestaurants → no device location, falling back to open vendors',
        );
        final page = await getRestaurantsPaged(category: category);
        return page.restaurants.where((r) => r.isOpen).take(6).toList();
      }

      final params = <String, dynamic>{
        'lat': position.latitude,
        'lng': position.longitude,
        'per_page': perPage,
        'radius': ?radius,
        if (search != null && search.trim().isNotEmpty) 'search': search.trim(),
        'business_type_id': ?businessTypeId,
        if (category != null && category.toLowerCase() != 'all')
          'category': category.toLowerCase().replaceAll(' ', '-'),
        'is_open': ?isOpen,
      };

      final response = await _client.get(
        ApiEndpoints.vendorsNearby,
        queryParameters: params,
      );
      final (list, _) = _extractPagedList(response);
      final restaurants = list
          .map((e) => Restaurant.fromJson(e as Map<String, dynamic>))
          .toList();
      appLogger.i(
        'RestaurantRepository.getNearbyRestaurants → ${restaurants.length} items',
      );
      return restaurants;
    } on DioException catch (e) {
      appLogger.e(
        'RestaurantRepository.getNearbyRestaurants → DioException',
        error: e,
      );
      rethrow;
    } catch (e, s) {
      appLogger.e(
        'RestaurantRepository.getNearbyRestaurants → error',
        error: e,
        stackTrace: s,
      );
      rethrow;
    }
  }

  /// Single restaurant detail.
  Future<Restaurant> getRestaurantById(String id) async {
    appLogger.d('RestaurantRepository.getRestaurantById → id=$id');
    try {
      final response = await _client.get(ApiEndpoints.vendorById(id));
      final payload = _extractSingle(response);
      final restaurant = Restaurant.fromJson(payload);
      appLogger.i(
        'RestaurantRepository.getRestaurantById → loaded id=${restaurant.id}',
      );
      return restaurant;
    } on DioException catch (e) {
      appLogger.e(
        'RestaurantRepository.getRestaurantById → DioException',
        error: e,
      );
      rethrow;
    } catch (e, s) {
      appLogger.e(
        'RestaurantRepository.getRestaurantById → error',
        error: e,
        stackTrace: s,
      );
      rethrow;
    }
  }

  /// Full menu for a restaurant, grouped by category key.
  Future<Map<String, List<MenuItem>>> getMenu(String restaurantId) async {
    appLogger.d('RestaurantRepository.getMenu → restaurantId=$restaurantId');
    try {
      final response = await _client.get(
        ApiEndpoints.vendorMenuItems(restaurantId),
      );
      final rawItems = _extractMenuItems(response);
      final items = rawItems
          .map(
            (e) => MenuItem.fromJson(
              e as Map<String, dynamic>,
              restaurantId: restaurantId,
            ),
          )
          .toList();

      final grouped = <String, List<MenuItem>>{};
      for (final item in items) {
        grouped.putIfAbsent(item.category, () => []).add(item);
      }

      appLogger.i(
        'RestaurantRepository.getMenu → ${items.length} items in ${grouped.keys.length} categories',
      );
      return grouped;
    } on DioException catch (e) {
      appLogger.e('RestaurantRepository.getMenu → DioException', error: e);
      rethrow;
    } catch (e, s) {
      appLogger.e(
        'RestaurantRepository.getMenu → error',
        error: e,
        stackTrace: s,
      );
      rethrow;
    }
  }

  /// Search restaurants + menu items by [query].
  Future<List<Restaurant>> search(String query) async {
    appLogger.d('RestaurantRepository.search → query=$query');
    try {
      final response = await _client.get(
        ApiEndpoints.vendors,
        queryParameters: {'search': query},
      );
      final (list, _) = _extractPagedList(response);
      final results = list
          .map((e) => Restaurant.fromJson(e as Map<String, dynamic>))
          .toList();

      appLogger.i('RestaurantRepository.search → ${results.length} results');
      return results;
    } on DioException catch (e) {
      appLogger.e('RestaurantRepository.search → DioException', error: e);
      rethrow;
    } catch (e, s) {
      appLogger.e(
        'RestaurantRepository.search → error',
        error: e,
        stackTrace: s,
      );
      rethrow;
    }
  }

  // ─── Private helpers ───────────────────────────────────────────────────────

  /// Handles the response shapes returned across vendor endpoints:
  ///   Shape A (flat):        { "data": [...], "meta": {...} }
  ///   Shape B (nested):      { "data": { "data": [...], "meta": {...} } }
  ///   Shape C (bare list):   [...]
  ///   Shape D (items/page):  { "data": { "items": [...], "pagination": {...} } }
  (List<dynamic>, Map<String, dynamic>) _extractPagedList(Response response) {
    final body = response.data;

    // Shape C — bare array
    if (body is List) return (body, {});

    if (body is Map<String, dynamic>) {
      final outer = body['data'];

      if (outer is Map<String, dynamic>) {
        // Shape D — outer["items"] is the list, outer["pagination"] is meta
        final items = outer['items'];
        if (items is List) {
          final pagination = outer['pagination'] as Map<String, dynamic>? ?? {};
          return (items, pagination);
        }

        // Shape B — outer["data"] is itself a map with nested data + meta
        final inner = outer['data'];
        final meta = outer['meta'] as Map<String, dynamic>? ?? {};
        if (inner is List) return (inner, meta);
      }

      // Shape A — outer["data"] is already the list
      if (outer is List) {
        final meta = body['meta'] as Map<String, dynamic>? ?? {};
        return (outer, meta);
      }
    }

    return (const [], {});
  }

  /// Flattens the menu endpoint's nested shape:
  ///   { "data": { "vendor": {...}, "sections": [ { "category": {...}, "items": [...] } ] } }
  List<dynamic> _extractMenuItems(Response response) {
    final body = response.data;
    if (body is! Map<String, dynamic>) return const [];
    final data = body['data'];
    if (data is! Map<String, dynamic>) return const [];
    final sections = data['sections'];
    if (sections is! List) return const [];

    final items = <dynamic>[];
    for (final section in sections) {
      if (section is Map<String, dynamic> && section['items'] is List) {
        items.addAll(section['items'] as List);
      }
    }
    return items;
  }

  Map<String, dynamic> _extractSingle(Response response) {
    final body = response.data;
    if (body is Map<String, dynamic>) {
      final d = body['data'];
      // Nested: { "data": { "data": {...} } }
      if (d is Map<String, dynamic>) {
        final inner = d['data'];
        if (inner is Map<String, dynamic>) return inner;
        return d;
      }
    }
    return const {};
  }
}
