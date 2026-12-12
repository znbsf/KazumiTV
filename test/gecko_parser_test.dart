import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/video_source/video_source_format.dart';
import 'package:kazumi/services/video_source/video_source_service.dart';
import 'package:kazumi/webview/video/impl/video_gecko_impl.dart';
import 'package:kazumi/webview/video/video_webview_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const bridge = MethodChannel('kazumi.tv/gecko');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const page = 'https://example.test/play/1';
  const media = 'https://cdn.test/path/stream.mp4?part=3';
  late VideoGeckoImpl controller;
  late List<VideoParserEvent> results;
  late List<String> candidates;
  late List<int> opened;
  late List<int> closed;
  late List<Object> errors;

  Future<void> send(int id, String method, String url,
      [String? playlist]) async {
    await messenger.handlePlatformMessage(
      'kazumi.tv/gecko/$id',
      bridge.codec.encodeMethodCall(
          MethodCall(method, {'url': url, 'playlist': playlist})),
      (_) {},
    );
    await Future<void>.delayed(Duration.zero);
  }

  setUp(() async {
    controller = VideoGeckoImpl();
    opened = [];
    closed = [];
    errors = [];
    results = [];
    candidates = [];
    messenger.setMockMethodCallHandler(bridge, (call) async {
      if (call.method == 'prepare') return true;
      final id = call.arguments['id'] as int;
      if (call.method == 'open') opened.add(id);
      if (call.method == 'close') closed.add(id);
      return null;
    });
    controller.onVideoURLParser.listen(results.add, onError: errors.add);
    controller.onNestedPageCandidate.listen(candidates.add);
    await controller.init();
  });
  tearDown(() async {
    await controller.dispose();
    messenger.setMockMethodCallHandler(bridge, null);
  });

  test('process loss is reported and the controller can open a new page',
      () async {
    await controller.loadUrl(page, false);
    await send(opened.single, 'failed', '');
    expect(errors.single, isA<VideoSourceNotFoundException>());
    await controller.loadUrl(page, false);
    await send(opened.last, 'media', media);
    expect(results.single.url, media);
    expect(closed.single, opened.first);
  });

  test('missing engine or startup failure selects system fallback', () async {
    expect(await VideoGeckoImpl.prepare(), isTrue);
    messenger.setMockMethodCallHandler(
        bridge, (_) async => throw PlatformException(code: 'not-ready'));
    expect(await VideoGeckoImpl.prepare(), isFalse);
    messenger.setMockMethodCallHandler(bridge, null);
    expect(await VideoGeckoImpl.prepare(), isFalse);
  });

  test('rejects stale, ad, blob, non-media HTML and duplicate replies',
      () async {
    await controller.loadUrl(page, false);
    final old = opened.single;
    await controller.loadUrl(page, false, offset: 27);
    final active = opened.last;
    expect(closed, [old]);
    expect(old, isNot(active));
    await send(old, 'media', media);
    await send(active, 'media', 'blob:https://video.test/invalid');
    await send(active, 'media', 'https://doubleclick.net/ad.mp4');
    await send(active, 'media', 'https://other.test/p.html');
    expect(candidates, ['https://other.test/p.html']);
    expect(results, isEmpty);
    await send(active, 'media', media);
    await send(active, 'media', 'https://other.test/other.mp4');
    expect(results.single.url, media);
    expect(results.single.offset, 27);
    await controller.dispose();
    expect(closed, [old, active]);
    await expectLater(controller.loadUrl(page, false),
        throwsA(isA<VideoSourceCancelledException>()));
  });

  test('iframe only mode preserves the signed query and ignores DOM media',
      () async {
    await controller.loadUrl(page, true);
    await send(opened.single, 'media', media);
    expect(results, isEmpty);
    await send(opened.single, 'frame',
        'https://player.test/?url=${Uri.encodeComponent(media)}');
    expect(results.single.url, media);
  });

  test('response playlists keep the API 10 body and resolution offset',
      () async {
    await controller.loadUrl(page, false, offset: 8);
    await send(opened.single, 'playlist', page, '<html>');
    expect(results, isEmpty);
    const body = '#EXTM3U\n#EXTINF:3,\n1.ts';
    await send(opened.single, 'playlist', page, body);
    expect(results.single.playlist, body);
    expect(results.single.offset, 8);
    expect(results.single.format, VideoSourceFormat.hls);
  });
}
