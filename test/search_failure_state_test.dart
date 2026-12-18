import 'dart:io';
import 'dart:async';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/platform/tv_mode.dart';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/pages/search/search_controller.dart';
import 'package:kazumi/repositories/collect_repository.dart';
import 'package:kazumi/repositories/search_history_repository.dart';
import 'package:kazumi/request/core/dio_factory.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late SearchPageController controller;
  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('kazumi_search_state_');
    PathProviderPlatform.instance = _Paths(temp.path);
    Hive.init(temp.path);
    await GStorage.init();
  });
  tearDownAll(() async {
    DioFactory.reset();
    await Hive.close();
    await flushLogs();
    await temp.delete(recursive: true);
  });
  setUp(() {
    TvMode.setEnabledForTesting(true);
    DioFactory.reset();
    controller =
        SearchPageController(CollectRepository(), SearchHistoryRepository());
  });

  tearDown(() => TvMode.setEnabledForTesting(false));

  for (final close in [false, true]) {
    test('replace or close cancels the actual request, close=$close', () async {
      final started = Completer<CancelToken>();
      var calls = 0;
      DioFactory.apiDio.interceptors.insert(0,
          InterceptorsWrapper(onRequest: (options, handler) {
        if (++calls == 1) {
          started.complete(options.cancelToken!);
          options.cancelToken!.whenCancel.then((e) => handler.reject(e));
        } else {
          handler.resolve(Response(
              requestOptions: options, statusCode: 200, data: {'data': []}));
        }
      }));
      final old = controller.searchBangumi('first', type: 'init');
      final token = await started.future.timeout(const Duration(seconds: 3));
      if (close) {
        controller.cancelSearch();
      } else {
        await controller.searchBangumi('second', type: 'init');
      }
      await old.timeout(const Duration(seconds: 3));
      expect(token.isCancelled, isTrue);
      expect(controller.isLoading, isFalse);
      expect(controller.isTimeOut, isFalse);
      expect(calls, close ? 1 : 2);
    });
  }

  test('short first-page reuse is route local and disabled in private mode',
      () async {
    var calls = 0;
    DioFactory.apiDio.interceptors.insert(0,
        InterceptorsWrapper(onRequest: (options, handler) {
      calls++;
      handler.resolve(Response(requestOptions: options, statusCode: 200, data: {
        'data': [
          {
            'id': 7,
            'type': 2,
            'name': 'test',
            'name_cn': '测试',
            'date': '2025-01-01',
            'rating': {'rank': 1, 'score': 7, 'total': 1},
            'images': <String, String>{}
          }
        ]
      }));
    }));
    await controller.searchBangumi('cached', type: 'init');
    expect(controller.bangumiList.single.id, 7);
    await controller.searchBangumi('cached', type: 'init');
    expect(calls, 1);
    controller.cancelSearch();
    await controller.searchBangumi('cached', type: 'init');
    expect(calls, 2);
    addTearDown(() => GStorage.putSetting(SettingsKeys.privateMode, false));
    await GStorage.putSetting(SettingsKeys.privateMode, true);
    await controller.searchBangumi('cached', type: 'init');
    await controller.searchBangumi('cached', type: 'init');
    expect(calls, 4);
  });

  test('successful empty search is not a network failure', () async {
    DioFactory.apiDio.interceptors.insert(0,
        InterceptorsWrapper(onRequest: (options, handler) {
      handler.resolve(Response(
          requestOptions: options,
          statusCode: 200,
          data: {'data': <dynamic>[]}));
    }));
    await controller.searchBangumi('empty', type: 'init');
    expect(controller.bangumiList, isEmpty);
    expect(controller.hasMoreSearchResults, isFalse);
    expect(controller.isLoading, isFalse);
    expect(controller.isTimeOut, isFalse);
  });

  test('failed search remains retryable without advancing its offset',
      () async {
    var failing = true;
    final offsets = <dynamic>[];
    DioFactory.apiDio.interceptors.insert(0,
        InterceptorsWrapper(onRequest: (options, handler) {
      offsets.add(options.uri.queryParameters['offset']);
      if (failing) {
        handler.reject(DioException(
            requestOptions: options, type: DioExceptionType.connectionTimeout));
      } else {
        handler.resolve(Response(
            requestOptions: options,
            statusCode: 200,
            data: {'data': <dynamic>[]}));
      }
    }));
    await controller.searchBangumi('retry', type: 'init');
    expect(controller.isTimeOut, isTrue);
    expect(controller.failureMessage, contains('超时'));
    expect(controller.isLoading, isFalse);
    expect(controller.hasMoreSearchResults, isTrue);
    final failedAttempts = offsets.length;
    expect(failedAttempts, inInclusiveRange(3, 4));
    failing = false;
    await controller.searchBangumi('retry');
    expect(offsets, List.filled(failedAttempts + 1, '0'));
    expect(controller.isTimeOut, isFalse);
    expect(controller.hasMoreSearchResults, isFalse);
  });

  test('automatic fallback success does not become a failed search', () async {
    var attempts = 0;
    DioFactory.apiDio.interceptors.insert(0,
        InterceptorsWrapper(onRequest: (options, handler) {
      if (attempts++ == 0) {
        handler.reject(DioException(
            requestOptions: options, type: DioExceptionType.connectionTimeout));
      } else {
        handler.resolve(Response(
            requestOptions: options,
            statusCode: 200,
            data: {'data': <dynamic>[]}));
      }
    }));
    await controller.searchBangumi('fallback', type: 'init');
    expect(attempts, 2);
    expect(controller.isTimeOut, isFalse);
    expect(controller.isLoading, isFalse);
    expect(controller.hasMoreSearchResults, isFalse);
  });
}
