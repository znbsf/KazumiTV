import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:kazumi/services/video_source/response_playlist.dart';
import 'package:kazumi/services/video_source/parser_fallback_memory.dart';
import 'package:kazumi/services/logging/playback_trace.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:kazumi/services/video_source/video_source_format.dart';
import 'package:kazumi/services/video_source/video_source_service.dart';
import 'package:kazumi/services/video_source/webview_video_source_service.dart';
import 'package:kazumi/webview/video/video_webview_controller.dart';

const _firstPage = 'https://example.test/episode/1';
const _secondPage = 'https://example.test/episode/2';
const _thirdPage = 'https://example.test/episode/3';
const _firstVideo = 'https://example.test/video/1.m3u8';
const _secondVideo = 'https://example.test/video/2.mp4';
const _staleVideo = 'https://example.test/video/stale.m3u8';

Future<void> _flushAsync() => Future<void>.delayed(Duration.zero);

class _TempPath extends PathProviderPlatform {
  _TempPath(this.path);
  final String path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

void main() {
  group('TV parser priority', () {
    late _FakeWebviewController system, gecko;
    late WebViewVideoSourceService service;
    late ParserOrder order;
    late int preparations;
    late Future<bool> Function() prepare;
    late String saved;
    late List<String> notices;
    late DateTime now;
    late ParserFallbackMemory memory;
    setUp(() {
      saved = '';
      notices = [];
      now = DateTime.utc(2026, 12, 12);
      memory = ParserFallbackMemory(
        read: () => saved,
        write: (value) async {
          saved = value;
        },
        now: () => now,
      );
      order = ParserOrder.systemFirst;
      preparations = 0;
      prepare = () async => true;
      system = _FakeWebviewController();
      gecko = _FakeWebviewController();
      system.onLoad = (_) async => system.emit(_firstVideo);
      gecko.onLoad = (_) async => gecko.emit(_secondVideo);
      service = WebViewVideoSourceService(
        parserOrder: () async => order,
        fallbackMemory: memory,
        onParserNotice: notices.add,
        prepareFeatures: () async {},
        prepareGecko: () {
          preparations++;
          return prepare();
        },
        controllerFactory: () => system,
        geckoFactory: () => gecko,
        diagnosticSink: (_) {},
      );
      addTearDown(service.dispose);
    });
    Future<VideoSource> resolve() => service.resolve(_firstPage,
        useLegacyParser: true,
        offset: 7,
        timeout: const Duration(milliseconds: 150));

    test('system hit never starts Gecko, preference changes on next resolve',
        () async {
      expect((await resolve()).url, _firstVideo);
      expect(preparations, 0);
      order = ParserOrder.geckoFirst;
      expect((await resolve()).url, _secondVideo);
      expect(system.disposals, 1);
      expect(gecko.loads, hasLength(1));
    });
    test('system timeout retries the same episode, offset and parser mode',
        () async {
      system.onLoad = null;
      expect((await resolve()).offset, 7);
      expect(gecko.loads, system.loads);
      expect(system.disposals, 1);
    });
    test('platform failure learns only for the original host across episodes',
        () async {
      system.initFailure = PlatformException(code: 'unavailable');
      expect((await resolve()).url, _secondVideo);
      expect(system.disposals, 1);
      expect(
          notices, ['正在使用 系统 WebView 解析', '系统 WebView 解析失败，切换到 GeckoView 重试']);
      expect((await service.resolve(_secondPage, useLegacyParser: true)).url,
          _secondVideo);
      expect(notices.last, '沿用本站上次成功的 GeckoView 解析');
      expect(gecko.loads, hasLength(2));
      system = _FakeWebviewController();
      system.onLoad = (_) async => system.emit(_firstVideo);
      expect(
          (await service.resolve('https://another.example.test/episode/2',
                  useLegacyParser: true))
              .url,
          _firstVideo);
      expect(gecko.disposals, 1);
    });
    test('remembered engine failure recovers the configured priority',
        () async {
      await memory.record(_firstPage, useBackup: true);
      gecko.onLoad =
          (_) async => gecko.emitError(const VideoSourceNotFoundException());
      expect((await resolve()).url, _firstVideo);
      expect(notices.last, 'GeckoView 解析失败，切换到 系统 WebView 重试');
      expect(memory.prefersBackup(_firstPage), isFalse);
      expect((await resolve()).url, _firstVideo);
      expect(gecko.loads, hasLength(1));
    });
    test('expiry is fixed even on hits and malformed data is ignored',
        () async {
      saved = 'bad json';
      expect(memory.prefersBackup(_firstPage), isFalse);
      await memory.record('https://EXAMPLE.test/path?secret=1',
          useBackup: true);
      expect((jsonDecode(saved) as Map).keys, ['example.test']);
      now = now.add(const Duration(hours: 23));
      expect((await resolve()).url, _secondVideo);
      now = now.add(const Duration(hours: 1));
      expect((await resolve()).url, _firstVideo);
    });
    test('invalid hosts are ignored and the oldest host is evicted', () async {
      await memory.record('file:///movie.mp4', useBackup: true);
      expect(saved, isEmpty);
      for (var i = 0; i <= ParserFallbackMemory.capacity; i++) {
        await memory.record('https://$i.test/1', useBackup: true);
      }
      expect((jsonDecode(saved) as Map).length, ParserFallbackMemory.capacity);
      expect(memory.prefersBackup('https://0.test/2'), isFalse);
      expect(memory.prefersBackup('https://1.test/2'), isTrue);
    });
    test('a preference change during retry prevents a stale write', () async {
      system.initFailure = PlatformException(code: 'unavailable');
      gecko.onLoad = (_) async {
        order = ParserOrder.geckoFirst;
        gecko.emit(_secondVideo);
      };
      expect((await resolve()).url, _secondVideo);
      expect(saved, isEmpty);
    });
    test('Gecko unavailable falls back to system', () async {
      order = ParserOrder.geckoFirst;
      prepare = () async => false;
      expect((await resolve()).url, _firstVideo);
      expect(gecko.initializations, 0);
      expect((await resolve()).url, _firstVideo);
      expect(notices.last, '沿用本站上次成功的 系统 WebView 解析');
    });
    test('both fail once without cycling', () async {
      order = ParserOrder.geckoFirst;
      gecko.onLoad =
          (_) async => gecko.emitError(const VideoSourceNotFoundException());
      system.onLoad =
          (_) async => system.emitError(const VideoSourceNotFoundException());
      await expectLater(
          resolve(), throwsA(isA<VideoSourceNotFoundException>()));
      expect(gecko.loads, hasLength(1));
      expect(system.loads, hasLength(1));
      expect(saved, isEmpty);
    });
    test('explicit rejection does not retry', () async {
      system.onLoad = (_) async =>
          system.emitError(const VideoSourceRejectedException('403'));
      await expectLater(
          resolve(), throwsA(isA<VideoSourceRejectedException>()));
      expect(saved, isEmpty);
      expect(preparations, 0);
    });
    test('system only never tries Gecko after failure', () async {
      order = ParserOrder.systemOnly;
      await memory.record(_firstPage, useBackup: true);
      expect((await resolve()).url, _firstVideo);
      expect(notices, isEmpty);
      system.onLoad =
          (_) async => system.emitError(const VideoSourceNotFoundException());
      await expectLater(
          resolve(), throwsA(isA<VideoSourceNotFoundException>()));
      expect(preparations, 0);
    });
    test('cancel during first page prevents retry', () async {
      system.onLoad = null;
      final result = resolve();
      await system.firstLoadStarted.future;
      service.cancel();
      await expectLater(result, throwsA(isA<VideoSourceCancelledException>()));
      expect(preparations, 0);
    });
    test('cancel during fallback preparation prevents late controller creation',
        () async {
      final started = Completer<void>();
      final gate = Completer<bool>();
      prepare = () {
        started.complete();
        return gate.future;
      };
      system.onLoad =
          (_) async => system.emitError(const VideoSourceNotFoundException());
      final result = resolve();
      await started.future;
      service.cancel();
      await expectLater(result, throwsA(isA<VideoSourceCancelledException>()));
      gate.complete(true);
      await _flushAsync();
      expect(saved, isEmpty);
      expect(gecko.initializations, 0);
    });
  });

  test('non-GET HLS becomes a local playlist for playback and download',
      () async {
    final dir = await Directory.systemTemp.createTemp('kazumi-hls-');
    final previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TempPath(dir.path);
    addTearDown(() async {
      PathProviderPlatform.instance = previous;
      await dir.delete(recursive: true);
    });
    final controller = _FakeWebviewController();
    controller.onLoad = (_) async => controller.emit(_firstVideo,
        format: VideoSourceFormat.hls, playlist: '#EXTM3U\nclip.ts\n');
    final service = _service(controllerFactory: () => controller);
    addTearDown(service.dispose);
    final source =
        await service.resolve(_firstPage, useLegacyParser: false, offset: 32);
    expect(source.offset, 32);
    expect(source.format, VideoSourceFormat.hls);
    expect(ResponsePlaylist.isTemporary(source.url), isTrue);
    expect(await ResponsePlaylist.read(source.url),
        '#EXTM3U\nhttps://example.test/video/clip.ts');
    await expectLater(
        ResponsePlaylist.read(_firstVideo), throwsFormatException);
  });

  for (final cancel in [true, false]) {
    test('lazy feature probe respects ${cancel ? 'cancellation' : 'timeout'}',
        () async {
      final probe = Completer<void>();
      final started = Completer<void>();
      var creations = 0;
      final controller = _FakeWebviewController();
      controller.onLoad = (_) async => controller.emit(_secondVideo);
      final service = WebViewVideoSourceService(
        prepareFeatures: () {
          if (!started.isCompleted) started.complete();
          return probe.future;
        },
        controllerFactory: () {
          creations++;
          return controller;
        },
        diagnosticSink: (_) {},
      );
      addTearDown(service.dispose);
      expect(started.isCompleted, isFalse);
      final result = service.resolve(_firstPage,
          useLegacyParser: false,
          timeout: Duration(milliseconds: cancel ? 1000 : 30));
      final failed = expectLater(
          result,
          throwsA(cancel
              ? isA<VideoSourceCancelledException>()
              : isA<VideoSourceTimeoutException>()));
      await started.future;
      if (cancel) service.cancel();
      await failed;
      probe.complete();
      await _flushAsync();
      expect(creations, 0);
      expect((await service.resolve(_secondPage, useLegacyParser: false)).url,
          _secondVideo);
      expect(creations, 1);
    });
  }

  test('stuck timeout diagnostics remain bounded and do not poison retry',
      () async {
    final gate = Completer<void>();
    final controller = _FakeWebviewController()..onSnapshot = () => gate.future;
    final service = _service(
        controllerFactory: () => controller,
        cleanupTimeout: const Duration(milliseconds: 20));
    addTearDown(service.dispose);
    await expectLater(
        service
            .resolve(_firstPage,
                useLegacyParser: false,
                timeout: const Duration(milliseconds: 20))
            .timeout(const Duration(seconds: 1)),
        throwsA(isA<VideoSourceTimeoutException>()));
    controller.onLoad = (_) async => controller.emit(_secondVideo);
    expect((await service.resolve(_secondPage, useLegacyParser: false)).url,
        _secondVideo);
    gate.completeError(StateError('late snapshot error'));
    await _flushAsync();
  });
  for (final cancelDuringInit in [true, false]) {
    test(
        'initialization is bounded and retired on ${cancelDuringInit ? 'cancel' : 'timeout'}',
        () async {
      final gate = Completer<void>();
      final old = _FakeWebviewController()..onInit = () => gate.future;
      final next = _FakeWebviewController();
      next.onLoad = (_) async => next.emit(_secondVideo);
      var creations = 0;
      final service =
          _service(controllerFactory: () => creations++ == 0 ? old : next);
      addTearDown(service.dispose);
      final future = service.resolve(_firstPage,
          useLegacyParser: false, timeout: const Duration(milliseconds: 30));
      final failed = expectLater(
          future,
          throwsA(cancelDuringInit
              ? isA<VideoSourceCancelledException>()
              : isA<VideoSourceTimeoutException>()));
      await _flushAsync();
      if (cancelDuringInit) service.cancel();
      await failed;
      expect(old.disposals, 1);
      expect(old.loads, isEmpty);
      expect((await service.resolve(_secondPage, useLegacyParser: false)).url,
          _secondVideo);
      gate.completeError(StateError('late native init failure'));
      await _flushAsync();
    });
  }
  const nested = 'https://nested.test/play/3.html?token=PRIVATE';
  for (final failure in ['timeout', 'not found']) {
    test('follows one explicit page only after $failure', () async {
      final records = <String>[];
      final controller = _FakeWebviewController();
      controller.onLoad = (url) async {
        if (url == _firstPage) {
          controller.candidate(nested);
          controller.candidate(nested);
          if (failure == 'not found') {
            controller.emitError(const VideoSourceNotFoundException());
          }
        } else {
          controller.emit(_secondVideo);
        }
      };
      final service = _service(
          controllerFactory: () => controller, diagnosticSink: records.add);
      addTearDown(service.dispose);
      final source = await service.resolve(_firstPage,
          useLegacyParser: false,
          offset: 37,
          timeout: const Duration(milliseconds: 30));
      expect(source.url, _secondVideo);
      expect(source.offset, 37);
      expect(controller.loads.map((load) => load.url), [_firstPage, nested]);
      expect(records.join(), isNot(contains('PRIVATE')));
      expect(records.join(), contains('nested_page'));
    });
  }

  test('normal success never follows a captured HTML candidate', () async {
    final controller = _FakeWebviewController();
    controller.onLoad = (_) async {
      controller.candidate(nested);
      controller.emit(_firstVideo);
    };
    final service = _service(controllerFactory: () => controller);
    addTearDown(service.dispose);
    expect((await service.resolve(_firstPage, useLegacyParser: false)).url,
        _firstVideo);
    expect(controller.loads, hasLength(1));
  });

  for (final candidates in [
    <String>[],
    [nested, 'https://other.test/4.html'],
    ['https://example.test/root.html#cycle'],
    ['https://googleads.example/ad.html'],
    ['javascript:alert(1)'],
  ]) {
    test(
        'no fallback for absent, ambiguous, cyclic or invalid candidates $candidates',
        () async {
      final controller = _FakeWebviewController();
      controller.onLoad = (_) async {
        for (final candidate in candidates) {
          controller.candidate(candidate);
        }
        controller.emitError(const VideoSourceNotFoundException());
      };
      final service = _service(controllerFactory: () => controller);
      addTearDown(service.dispose);
      await expectLater(
          service.resolve('https://example.test/root.html',
              useLegacyParser: false),
          throwsA(isA<VideoSourceNotFoundException>()));
      expect(controller.loads, hasLength(1));
    });
  }

  test('nested page has a deadline and cannot recurse into a third page',
      () async {
    final controller = _FakeWebviewController();
    controller.onLoad = (url) async {
      controller
          .candidate(url == _firstPage ? nested : 'https://third.test/4.html');
      if (url == _firstPage) {
        controller.emitError(const VideoSourceNotFoundException());
      }
    };
    final service = _service(
        controllerFactory: () => controller,
        nestedPageTimeout: const Duration(milliseconds: 20));
    addTearDown(service.dispose);
    await expectLater(service.resolve(_firstPage, useLegacyParser: false),
        throwsA(isA<VideoSourceTimeoutException>()));
    expect(controller.loads.map((load) => load.url), [_firstPage, nested]);
  });

  for (final cancelAtNested in [false, true]) {
    test(
        'cancel during ${cancelAtNested ? 'nested' : 'original'} page prevents late recovery',
        () async {
      final controller = _FakeWebviewController();
      final reached = Completer<void>();
      controller.onLoad = (url) async {
        controller.candidate(nested);
        if (cancelAtNested && url == _firstPage) {
          controller.emitError(const VideoSourceNotFoundException());
        } else if (!reached.isCompleted) {
          reached.complete();
        }
      };
      final service = _service(controllerFactory: () => controller);
      addTearDown(service.dispose);
      final future = service.resolve(_firstPage, useLegacyParser: false);
      final cancelled =
          expectLater(future, throwsA(isA<VideoSourceCancelledException>()));
      await reached.future;
      service.cancel();
      await cancelled;
      controller.candidate('https://stale.test/old.html');
      controller.emit(_staleVideo);
      expect(controller.loads, hasLength(cancelAtNested ? 2 : 1));
      controller.onLoad = (_) async => controller.emit(_secondVideo);
      expect((await service.resolve(_secondPage, useLegacyParser: true)).url,
          _secondVideo);
    });
  }

  test('unexpected parser error never triggers nested fallback', () async {
    final controller = _FakeWebviewController();
    final error = StateError('unexpected failure');
    controller.onLoad = (_) async {
      controller.candidate(nested);
      controller.emitError(error);
    };
    final service = _service(controllerFactory: () => controller);
    addTearDown(service.dispose);
    await expectLater(service.resolve(_firstPage, useLegacyParser: false),
        throwsA(same(error)));
    expect(controller.loads, hasLength(1));
  });

  test('parser timeout persists structured resource error without secrets',
      () async {
    final records = <String>[];
    final controller = _FakeWebviewController();
    controller.onLoad = (_) async {
      controller.reportDiagnostic(
          'resource_error',
          'https://cdn.test/private?sign=HIDDEN',
          'code=-101 mainFrame=false connection reset');
    };
    final service = _service(
        controllerFactory: () => controller, diagnosticSink: records.add);
    addTearDown(service.dispose);
    await expectLater(
        service.resolve(_firstPage,
            useLegacyParser: true, timeout: const Duration(milliseconds: 20)),
        throwsA(isA<VideoSourceTimeoutException>()));
    final result = jsonDecode(records.single) as Map;
    expect(result['outcome'], 'timeout');
    expect(records.single, contains('connection reset'));
    expect(records.single, contains('cdn.test#'));
    expect(records.single, isNot(contains('HIDDEN')));
    controller.reportDiagnostic('late', _firstPage, 'ignored');
    expect(records, hasLength(1));
  });

  test('cancel and successful retry retain separate diagnostic outcomes',
      () async {
    final records = <String>[];
    final controller = _FakeWebviewController();
    final service = _service(
        controllerFactory: () => controller, diagnosticSink: records.add);
    addTearDown(service.dispose);
    final first = service.resolve(_firstPage, useLegacyParser: false);
    final cancelled =
        expectLater(first, throwsA(isA<VideoSourceCancelledException>()));
    await controller.firstLoadStarted.future;
    service.cancel();
    await cancelled;
    controller.onLoad = (_) async => controller.emit(_secondVideo);
    await service.resolve(_secondPage, useLegacyParser: false);
    final outcomes = records.map((r) => jsonDecode(r) as Map).toList();
    expect(outcomes.map((r) => r['outcome']), ['cancelled', 'resolved']);
    expect(outcomes[0]['session'], isNot(outcomes[1]['session']));
    expect(outcomes.last['events'].last['resource'], contains('example.test#'));
  });

  for (final stuckPhase in ['load', 'unload']) {
    test('retires stuck $stuckPhase and lets the next request complete',
        () async {
      final gate = Completer<void>();
      final old = _FakeWebviewController();
      if (stuckPhase == 'load') {
        old.onLoad = (_) => gate.future;
      } else {
        old.onLoad = (_) async {
          old.emit(_firstVideo);
        };
        old.onUnload = () => gate.future;
      }
      final next = _FakeWebviewController();
      next.onLoad = (_) async {
        next.emit(_secondVideo);
      };
      var creations = 0;
      final service = _service(
          controllerFactory: () => creations++ == 0 ? old : next,
          cleanupTimeout: const Duration(milliseconds: 20));
      addTearDown(service.dispose);
      final first = service.resolve(_firstPage, useLegacyParser: false);
      final firstOutcome =
          first.then<Object>((s) => s, onError: (Object e) => e);
      await old.firstLoadStarted.future;
      await _flushAsync();
      final second = service.resolve(_secondPage, useLegacyParser: true);
      final source = await second.timeout(const Duration(seconds: 1));
      expect(source.url, _secondVideo);
      expect(creations, 2);
      expect(old.disposals, 1);
      expect(old.hasParserListener, isFalse);
      expect(next.loads, hasLength(1));
      gate.completeError(StateError('late retired native failure'));
      await _flushAsync();
      final outcome = await firstOutcome;
      if (stuckPhase == 'load') {
        expect(outcome, isA<VideoSourceCancelledException>());
      }
    });
  }
  test('load that never returns must not defeat the resolution timeout',
      () async {
    final gate = Completer<void>();
    final controller = _FakeWebviewController()..onLoad = (_) => gate.future;
    final service = _service(
        controllerFactory: () => controller,
        cleanupTimeout: const Duration(milliseconds: 20));
    Object? outcome;
    final resolving = service
        .resolve(_firstPage,
            useLegacyParser: false, timeout: const Duration(milliseconds: 20))
        .then<void>((_) {
      outcome = 'success';
    }, onError: (Object error) {
      outcome = error;
    });
    await controller.firstLoadStarted.future;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final observedBeforeLoadReturned = outcome;
    // Release the fixture even on the old implementation so this regression
    // reports an assertion, rather than leaving a test process hung.
    gate.complete();
    await resolving;
    await service.dispose();
    expect(observedBeforeLoadReturned, isA<VideoSourceTimeoutException>());
  });
  for (final useLegacyParser in [true, false]) {
    test('captures early URL before load completes (legacy=$useLegacyParser)',
        () async {
      final loadGate = Completer<void>();
      final controller = _FakeWebviewController();
      controller.onLoad = (_) {
        // Deliberately synchronous: the service must already be listening.
        expect(controller.hasParserListener, isTrue);
        controller.emit(_firstVideo, format: VideoSourceFormat.hls);
        return loadGate.future;
      };
      final service = _service(controllerFactory: () => controller);
      addTearDown(service.dispose);

      var completed = false;
      final resolve = service.resolve(
        _firstPage,
        useLegacyParser: useLegacyParser,
        offset: 42,
      )..then((_) => completed = true);
      await controller.firstLoadStarted.future;
      await _flushAsync();
      expect(completed, isFalse);
      expect(controller.unloads, 0);

      loadGate.complete();
      final source = await resolve;
      expect(source.url, _firstVideo);
      expect(source.offset, 42);
      expect(source.format, VideoSourceFormat.hls);
      expect(source.type, VideoSourceType.online);
      expect(controller.loads.single.useLegacyParser, useLegacyParser);
      expect(controller.unloads, 1);
      expect(controller.hasParserListener, isFalse);
      expect(controller.disposals, 0);
    });
  }

  test('superseding request waits for old load and unload, ignoring late URLs',
      () async {
    final loadGate = Completer<void>();
    final unloadGate = Completer<void>();
    final controller = _FakeWebviewController();
    controller.onLoad = (url) {
      if (url == _firstPage) return loadGate.future;
      controller.emit(_secondVideo);
      return Future<void>.value();
    };
    controller.onUnload = () =>
        controller.unloads == 1 ? unloadGate.future : Future<void>.value();
    final service = _service(controllerFactory: () => controller);
    addTearDown(service.dispose);

    final first = service.resolve(_firstPage, useLegacyParser: true);
    final cancelled =
        expectLater(first, throwsA(isA<VideoSourceCancelledException>()));
    await controller.firstLoadStarted.future;
    final second =
        service.resolve(_secondPage, useLegacyParser: false, offset: 7);
    await _flushAsync();
    expect(controller.hasParserListener, isFalse);
    expect(controller.loads.map((load) => load.url), [_firstPage]);
    controller.emit(_staleVideo);
    loadGate.complete();
    await _flushAsync();
    expect(controller.unloads, 1);
    expect(controller.loads, hasLength(1));
    controller.emit(_staleVideo);
    unloadGate.complete();

    await cancelled;
    final source = await second;
    expect(source.url, _secondVideo);
    expect(source.offset, 7);
    expect(controller.loads.map((load) => load.url), [_firstPage, _secondPage]);
    expect(controller.initializations, 1);
    expect(controller.unloads, 2);
    expect(controller.hasParserListener, isFalse);
  });

  test('superseded queued request never loads its page', () async {
    final unloadGate = Completer<void>();
    final controller = _FakeWebviewController();
    controller.onLoad = (url) {
      if (url == _thirdPage) controller.emit(_secondVideo);
      return Future<void>.value();
    };
    controller.onUnload = () =>
        controller.unloads == 1 ? unloadGate.future : Future<void>.value();
    final service = _service(controllerFactory: () => controller);
    addTearDown(service.dispose);

    final first = service.resolve(_firstPage, useLegacyParser: false);
    final firstCancelled =
        expectLater(first, throwsA(isA<VideoSourceCancelledException>()));
    await controller.firstLoadStarted.future;
    final second = service.resolve(_secondPage, useLegacyParser: false);
    final secondCancelled =
        expectLater(second, throwsA(isA<VideoSourceCancelledException>()));
    final third = service.resolve(_thirdPage, useLegacyParser: false);
    await _flushAsync();
    expect(controller.loads.map((load) => load.url), [_firstPage]);
    controller.emit(_staleVideo);
    unloadGate.complete();

    await Future.wait([firstCancelled, secondCancelled]);
    expect((await third).url, _secondVideo);
    expect(controller.loads.map((load) => load.url), [_firstPage, _thirdPage]);
    expect(controller.unloads, 2);
  });

  test('explicit cancel detaches parser before unloading and permits reuse',
      () async {
    final unloadGate = Completer<void>();
    final controller = _FakeWebviewController();
    controller.onUnload = () =>
        controller.unloads == 1 ? unloadGate.future : Future<void>.value();
    final service = _service(controllerFactory: () => controller);
    addTearDown(service.dispose);

    final first = service.resolve(_firstPage, useLegacyParser: true);
    final cancelled =
        expectLater(first, throwsA(isA<VideoSourceCancelledException>()));
    await controller.firstLoadStarted.future;
    service.cancel();
    await _flushAsync();
    expect(controller.hasParserListener, isFalse);
    expect(controller.unloads, 1);
    controller.emit(_staleVideo);
    unloadGate.complete();
    await cancelled;

    controller.onLoad = (_) {
      controller.emit(_secondVideo);
      return Future<void>.value();
    };
    expect((await service.resolve(_secondPage, useLegacyParser: false)).url,
        _secondVideo);
    expect(controller.initializations, 1);
    expect(controller.hasParserListener, isFalse);
  });

  test('timeout removes parser subscription and does not poison next request',
      () async {
    final controller = _FakeWebviewController();
    final service = _service(controllerFactory: () => controller);
    addTearDown(service.dispose);

    const timeout = Duration(milliseconds: 20);
    await expectLater(
      service.resolve(_firstPage, useLegacyParser: false, timeout: timeout),
      throwsA(isA<VideoSourceTimeoutException>()
          .having((error) => error.timeout, 'timeout', timeout)),
    );
    expect(controller.hasParserListener, isFalse);
    expect(controller.unloads, 1);
    controller.emit(_staleVideo);
    controller.onLoad = (_) {
      controller.emit(_secondVideo);
      return Future<void>.value();
    };
    expect((await service.resolve(_secondPage, useLegacyParser: false)).url,
        _secondVideo);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(controller.unloads, 2);
    expect(controller.hasParserListener, isFalse);
  });

  test('load failure cleans subscription and preserves original error',
      () async {
    final failure = StateError('load failed');
    final controller = _FakeWebviewController()
      ..onLoad = (_) => Future<void>.error(failure);
    final service = _service(controllerFactory: () => controller);
    addTearDown(service.dispose);

    await expectLater(
      service.resolve(_firstPage, useLegacyParser: false),
      throwsA(same(failure)),
    );
    expect(controller.hasParserListener, isFalse);
    expect(controller.unloads, 1);
    controller.onLoad = (_) {
      controller.emit(_secondVideo);
      return Future<void>.value();
    };
    expect((await service.resolve(_secondPage, useLegacyParser: false)).url,
        _secondVideo);
  });

  test('early parser error is handled while load is still pending', () async {
    final loadGate = Completer<void>();
    final failure = StateError('parser failed');
    final controller = _FakeWebviewController()
      ..onLoad = (_) => loadGate.future;
    final service = _service(controllerFactory: () => controller);
    addTearDown(service.dispose);

    final resolving = service.resolve(_firstPage, useLegacyParser: false);
    final failed = expectLater(resolving, throwsA(same(failure)));
    await controller.firstLoadStarted.future;
    controller.emitError(failure);
    await _flushAsync();
    expect(controller.hasParserListener, isFalse);
    expect(controller.unloads, 0);
    loadGate.complete();
    await failed;
    expect(controller.unloads, 1);
  });

  test('closing parser stream fails without waiting for timeout', () async {
    final controller = _FakeWebviewController();
    final service = _service(controllerFactory: () => controller);
    addTearDown(service.dispose);

    final resolving = service.resolve(_firstPage, useLegacyParser: false);
    final failed =
        expectLater(resolving, throwsA(isA<VideoSourceNotFoundException>()));
    await controller.firstLoadStarted.future;
    await controller.closeParser();
    await failed;
    expect(controller.hasParserListener, isFalse);
    expect(controller.unloads, 1);
  });

  test('initialization failure disposes failed controller and can retry',
      () async {
    final failure = StateError('init failed');
    final failedController = _FakeWebviewController()..initFailure = failure;
    final goodController = _FakeWebviewController();
    goodController.onLoad = (_) {
      goodController.emit(_secondVideo);
      return Future<void>.value();
    };
    final controllers = [failedController, goodController].iterator;
    final service = _service(controllerFactory: () {
      expect(controllers.moveNext(), isTrue);
      return controllers.current;
    });
    addTearDown(service.dispose);

    await expectLater(
      service.resolve(_firstPage, useLegacyParser: false),
      throwsA(same(failure)),
    );
    expect(failedController.disposals, 1);
    expect(failedController.loads, isEmpty);
    expect(failedController.hasParserListener, isFalse);
    expect((await service.resolve(_secondPage, useLegacyParser: false)).url,
        _secondVideo);
  });

  test('dispose cancels pending load, drains serial work and closes logs',
      () async {
    final loadGate = Completer<void>();
    final controller = _FakeWebviewController()
      ..onLoad = (_) => loadGate.future;
    final service = _service(controllerFactory: () => controller);
    final logs = <String>[];
    var logsClosed = false;
    final logSubscription =
        service.onLog.listen(logs.add, onDone: () => logsClosed = true);
    addTearDown(logSubscription.cancel);
    addTearDown(service.dispose);

    final resolving = service.resolve(_firstPage, useLegacyParser: false);
    final cancelled =
        expectLater(resolving, throwsA(isA<VideoSourceCancelledException>()));
    await controller.firstLoadStarted.future;
    controller.logEventController.add('load started');
    await _flushAsync();
    expect(logs, ['load started']);

    var disposed = false;
    final disposal = service.dispose()..then((_) => disposed = true);
    await _flushAsync();
    expect(controller.hasParserListener, isFalse);
    expect(disposed, isFalse);
    expect(controller.unloads, 0);
    controller.emit(_staleVideo);
    await expectLater(
      service.resolve(_secondPage, useLegacyParser: false),
      throwsA(isA<VideoSourceCancelledException>()),
    );
    loadGate.complete();
    await cancelled;
    await disposal;
    expect(controller.unloads, 1);
    expect(controller.disposals, 1);
    expect(controller.hasParserListener, isFalse);
    expect(controller.parserClosed, isTrue);
    expect(logsClosed, isTrue);
    expect(controller.loads.map((load) => load.url), [_firstPage]);
  });
}

class _FakeWebviewController extends VideoWebviewController<Object> {
  _FakeWebviewController() {
    _parser = StreamController<VideoParserEvent>.broadcast(
      sync: true,
      onListen: () => hasParserListener = true,
      onCancel: () => hasParserListener = false,
    );
  }

  late final StreamController<VideoParserEvent> _parser;
  final firstLoadStarted = Completer<void>();
  final loads = <({String url, bool useLegacyParser, int offset})>[];
  Future<void> Function(String url)? onLoad;
  Future<void> Function()? onUnload;
  Future<void> Function()? onInit;
  Future<void> Function()? onSnapshot;
  Object? initFailure;
  int initializations = 0;
  int unloads = 0;
  int disposals = 0;
  bool hasParserListener = false;
  bool get parserClosed => _parser.isClosed;

  @override
  Stream<VideoParserEvent> get onVideoURLParser => _parser.stream;

  void emit(String url,
          {VideoSourceFormat format = VideoSourceFormat.auto,
          String? playlist}) =>
      _parser
          .add((url: url, offset: offset, format: format, playlist: playlist));

  void emitError(Object error) => _parser.addError(error, StackTrace.current);
  void candidate(String url) => notifyNestedPageCandidate(url);

  Future<void> closeParser() => _parser.close();

  @override
  Future<void> captureParserSnapshot() async => onSnapshot?.call();

  @override
  Future<void> init() async {
    initializations++;
    if (initFailure != null) throw initFailure!;
    await onInit?.call();
  }

  @override
  Future<void> loadUrl(String url, bool useLegacyParser, {int offset = 0}) {
    expect(disposals, 0);
    this.offset = offset;
    loads.add((url: url, useLegacyParser: useLegacyParser, offset: offset));
    if (!firstLoadStarted.isCompleted) firstLoadStarted.complete();
    return onLoad?.call(url) ?? Future<void>.value();
  }

  @override
  Future<void> unloadPage() async {
    expect(hasParserListener, isFalse,
        reason:
            'No URL subscription may survive into unload or the next load.');
    unloads++;
    await onUnload?.call();
  }

  @override
  Future<void> dispose() async {
    disposals++;
    expect(hasParserListener, isFalse);
    await _parser.close();
    disposeEventControllers();
  }
}

WebViewVideoSourceService _service({
  required VideoWebviewController Function() controllerFactory,
  Duration cleanupTimeout = const Duration(seconds: 2),
  Duration nestedPageTimeout = const Duration(seconds: 10),
  PlaybackTraceSink? diagnosticSink,
}) =>
    WebViewVideoSourceService(
      controllerFactory: controllerFactory,
      cleanupTimeout: cleanupTimeout,
      nestedPageTimeout: nestedPageTimeout,
      diagnosticSink: diagnosticSink ?? (_) {},
    );
