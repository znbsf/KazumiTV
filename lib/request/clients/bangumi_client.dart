import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:kazumi/request/config/api_endpoints.dart';
import 'package:kazumi/request/core/dio_factory.dart';
import 'package:kazumi/request/core/network_error_mapper.dart';
import 'package:kazumi/utils/constants.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/utils/bangumi_mirror_credentials.dart';
import 'package:kazumi/utils/crypto.dart';
import 'package:kazumi/request/clients/bangumi_public_route.dart';
import 'package:kazumi/services/logging/logger.dart';

class BangumiClient {
  BangumiClient._();

  static final BangumiClient instance = BangumiClient._();
  static const _searchBudget = Duration(seconds: 18);
  static const _mirrorAttemptBudget = Duration(seconds: 5);
  static const _mirrorCooldown = Duration(minutes: 2);
  final _failedSearchMirrors = Expando<Map<String, DateTime>>();

  Future<dynamic> get(
    String url, {
    Map<String, dynamic>? queryParameters,
    bool requiresAuth = false,
    String? accessToken,
    CancelToken? cancelToken,
  }) async {
    final route = !requiresAuth &&
            accessToken == null &&
            GStorage.getSetting(SettingsKeys.enableBangumiProxy)
        ? BangumiPublicRoute.match(url, 'GET')
        : null;
    if (route != null) {
      return _publicRequest(
        route,
        'GET',
        first: route.isComments && !_hasMirrorCredentials ? route.mirror : null,
        queryParameters: queryParameters,
        cancelToken: cancelToken,
      );
    }
    try {
      final response = await DioFactory.apiDio.get(
        url,
        queryParameters: queryParameters,
        options: Options(
          headers: _headers(
            requiresAuth: requiresAuth,
            accessToken: accessToken,
            url: url,
            method: 'GET',
          ),
        ),
        cancelToken: cancelToken,
      );
      return response.data;
    } on DioException catch (e) {
      throw await NetworkErrorMapper.mapException(e);
    }
  }

  Future<dynamic> post(
    String url, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    bool requiresAuth = false,
    CancelToken? cancelToken,
  }) async {
    final route =
        !requiresAuth && GStorage.getSetting(SettingsKeys.enableBangumiProxy)
            ? BangumiPublicRoute.match(url, 'POST')
            : null;
    if (route != null) {
      return _publicRequest(
        route,
        'POST',
        interactiveSearch: true,
        first: !_hasMirrorCredentials ? route.mirror : null,
        data: data,
        queryParameters: queryParameters,
        cancelToken: cancelToken,
      );
    }
    try {
      final response = await DioFactory.apiDio.post(
        url,
        data: data,
        queryParameters: queryParameters,
        options: Options(
          headers: _headers(
            requiresAuth: requiresAuth,
            url: url,
            method: 'POST',
            data: data,
          ),
        ),
        cancelToken: cancelToken,
      );
      return response.data;
    } on DioException catch (e) {
      throw await NetworkErrorMapper.mapException(e);
    }
  }

  bool get _hasMirrorCredentials =>
      (bangumiMirrorCredentials['id']?.trim().isNotEmpty ?? false) &&
      (bangumiMirrorCredentials['value']?.trim().isNotEmpty ?? false);

  /// Used when a Kazumi-specific catalogue is unavailable. The payload is
  /// still public search, even in builds with Kazumi signing credentials.
  Future<dynamic> publicSearch({
    required Object data,
    required int limit,
    required int offset,
    CancelToken? cancelToken,
  }) {
    final url = ApiEndpoints.formatUrl(
      ApiEndpoints.bangumiAPIDomain + ApiEndpoints.bangumiRankSearch,
      [limit, offset],
    );
    final route = BangumiPublicRoute.match(url, 'POST')!;
    return _publicRequest(
      route,
      'POST',
      first: GStorage.getSetting(SettingsKeys.enableBangumiProxy)
          ? route.mirror
          : route.official,
      data: data,
      cancelToken: cancelToken,
    );
  }

  /// Trending fallback must bypass Kazumi after its popular catalogue fails.
  Future<dynamic> publicTrends({
    required int limit,
    required int offset,
    CancelToken? cancelToken,
  }) {
    final url =
        ApiEndpoints.bangumiAPINextDomain + ApiEndpoints.bangumiTrendsNext;
    final route = BangumiPublicRoute.match(url, 'GET')!;
    return _publicRequest(
      route,
      'GET',
      first: GStorage.getSetting(SettingsKeys.enableBangumiProxy)
          ? route.mirror
          : route.official,
      queryParameters: {'type': 2, 'limit': limit, 'offset': offset},
      cancelToken: cancelToken,
    );
  }

  Future<dynamic> _publicRequest(
    BangumiPublicRoute route,
    String method, {
    bool interactiveSearch = false,
    Uri? first,
    Object? data,
    Map<String, dynamic>? queryParameters,
    CancelToken? cancelToken,
  }) async {
    // null denotes the existing Kazumi interceptor route. Distinct explicit
    // URLs bypass that interceptor, so the final official attempt is direct.
    final attempts = <Uri?>[first];
    if (first != route.mirror && first != route.official) {
      attempts.add(route.mirror);
    }
    if (first != route.official) {
      final secondary = route.secondarySearchMirror;
      if (secondary != null) attempts.add(secondary);
      attempts.add(route.official);
    }
    final dio = DioFactory.apiDio;
    final cooling = _failedSearchMirrors[dio] ??= {};
    final now = DateTime.now();
    cooling.removeWhere((_, until) => !until.isAfter(now));
    if (interactiveSearch) {
      attempts.removeWhere((target) =>
          target != null &&
          target != route.official &&
          cooling.containsKey(target.host));
    }
    final elapsed = Stopwatch()..start();
    for (var i = 0; i < attempts.length; i++) {
      final target = attempts[i];
      final host =
          target?.host ?? Uri.parse(ApiEndpoints.bangumiMirrorDomain).host;
      final publicMirror = target != null && target != route.official;
      try {
        if (cancelToken?.isCancelled ?? false) throw cancelToken!.cancelError!;
        final url = (target ?? route.official).toString();
        Future<Response<dynamic>> dispatch(CancelToken? token) => dio.request(
              url,
              data: data,
              queryParameters: queryParameters,
              cancelToken: token,
              options: Options(
                method: method,
                followRedirects: !publicMirror,
                extra: target == null
                    ? null
                    : {DioFactory.bypassBangumiMirrorExtra: true},
                headers: _headers(
                  requiresAuth: false,
                  url: route.official.toString(),
                  method: method,
                  data: data,
                  includeSyncToken: false,
                  signMirrorRequest: target == null,
                ),
              ),
            );
        final response = interactiveSearch
            ? await _searchAttempt(
                dispatch,
                url,
                cancelToken,
                _searchBudget - elapsed.elapsed,
                last: i == attempts.length - 1,
              )
            : await dispatch(cancelToken);
        route.validate(response.data);
        if (interactiveSearch) {
          cooling.remove(host);
          KazumiLogger().i('Bangumi public search succeeded: $host');
        }
        return response.data;
      } on DioException catch (e) {
        if (cancelToken?.isCancelled == true) {
          throw await NetworkErrorMapper.mapException(
              cancelToken!.cancelError!);
        }
        if (e.type == DioExceptionType.cancel) {
          throw await NetworkErrorMapper.mapException(e);
        }
        final status = e.response?.statusCode ?? 0;
        final canRetry = BangumiPublicRoute.canRetry(e) ||
            (publicMirror && status >= 300 && status < 400);
        if (interactiveSearch && publicMirror && canRetry) {
          cooling[host] = DateTime.now().add(_mirrorCooldown);
        }
        final next = i < attempts.length - 1 && canRetry
            ? ' -> ${attempts[i + 1]!.host}'
            : '';
        KazumiLogger().w('Bangumi public request: ${route.official.path} $host '
            '${e.type.name}/${e.response?.statusCode ?? "-"}$next');
        if (next.isEmpty) throw await NetworkErrorMapper.mapException(e);
      } on FormatException catch (e, stack) {
        if (cancelToken?.isCancelled == true) {
          throw await NetworkErrorMapper.mapException(
              cancelToken!.cancelError!);
        }
        if (interactiveSearch && publicMirror) {
          cooling[host] = DateTime.now().add(_mirrorCooldown);
        }
        final next =
            i < attempts.length - 1 ? ' -> ${attempts[i + 1]!.host}' : '';
        KazumiLogger().w('Bangumi public request: ${route.official.path} $host '
            'invalid response$next');
        if (next.isEmpty) throw NetworkErrorMapper.parse(e, stack);
      }
    }
    throw StateError('Public Bangumi route has no attempts');
  }

  Future<Response<dynamic>> _searchAttempt(
    Future<Response<dynamic>> Function(CancelToken) dispatch,
    String url,
    CancelToken? caller,
    Duration remaining, {
    required bool last,
  }) async {
    final attempt = CancelToken();
    final budget = last || remaining < _mirrorAttemptBudget
        ? remaining
        : _mirrorAttemptBudget;
    DioException timeout() => DioException.receiveTimeout(
          timeout: budget.isNegative ? Duration.zero : budget,
          requestOptions: RequestOptions(path: url, method: 'POST'),
        );
    if (budget <= Duration.zero) throw timeout();
    caller?.whenCancel.then((error) => attempt.cancel(error.error));
    return dispatch(attempt).timeout(budget, onTimeout: () {
      attempt.cancel('Bangumi search deadline');
      throw timeout();
    });
  }

  Map<String, dynamic> _headers({
    required bool requiresAuth,
    String? accessToken,
    required String url,
    required String method,
    Object? data,
    bool signMirrorRequest = true,
    bool includeSyncToken = true,
  }) {
    final headers = <String, dynamic>{...bangumiHTTPHeader};
    final bangumiSyncEnable =
        GStorage.getSetting(SettingsKeys.bangumiSyncEnable);
    final token = (accessToken ??
            GStorage.getSetting<String>(SettingsKeys.bangumiAccessToken))
        .trim();
    if ((requiresAuth || (includeSyncToken && bangumiSyncEnable)) &&
        token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    if (signMirrorRequest && _shouldSignProtectedMirrorRequest(url, method)) {
      final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final body = data == null ? '' : jsonEncode(data);
      headers['X-AppId'] = bangumiMirrorCredentials['id'];
      headers['X-Timestamp'] = timestamp;
      headers['X-Signature'] = generateBangumiMirrorSearchSignature(
        method: method,
        path: Uri.parse(url).path,
        body: body,
        timestamp: timestamp,
      );
    }
    return headers;
  }

  bool _shouldSignProtectedMirrorRequest(String url, String method) {
    final enableBangumiProxy =
        GStorage.getSetting(SettingsKeys.enableBangumiProxy);
    if (!enableBangumiProxy) {
      return false;
    }
    final path = Uri.parse(url).path;
    if (method == 'POST' && path == '/v0/search/subjects') {
      return true;
    }
    if (method != 'GET') {
      return false;
    }
    return path.startsWith('/p1/subjects/') && path.endsWith('/comments') ||
        path.startsWith('/p1/episodes/') && path.endsWith('/comments') ||
        path.startsWith('/p1/characters/') && path.endsWith('/comments');
  }
}
