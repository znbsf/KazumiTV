import 'dart:async';

import 'package:flutter/services.dart';
import 'package:kazumi/services/video_source/video_source_service.dart';
import 'package:kazumi/webview/video/video_parser_url.dart';
import 'package:kazumi/webview/video/video_webview_controller.dart';

/// The browser owns only the page. Flutter validates candidates and the
/// existing player owns playback. Never share an event channel across loads.
class VideoGeckoImpl extends VideoWebviewController<void> {
  static const _channel = MethodChannel('kazumi.tv/gecko');
  static int _sequence = 0;
  int? _active;
  bool _disposed = false;
  Timer? _rejectionTimer;

  // The capability check must not create a GeckoRuntime or install extensions.
  static Future<bool> isAvailable() =>
      _probe('isAvailable', const Duration(seconds: 1));

  static Future<bool> prepare() =>
      _probe('prepare', const Duration(seconds: 5));

  static Future<bool> _probe(String method, Duration timeout) async {
    try {
      return await _channel.invokeMethod<bool>(method).timeout(timeout) ??
          false;
    } on MissingPluginException {
      return false; // Standard APK or detached Activity.
    } on PlatformException {
      return false;
    } on TimeoutException {
      return false;
    }
  }

  @override
  Future<void> init() async {
    initEventController.add(true);
  }

  static MethodChannel _events(int id) => MethodChannel('kazumi.tv/gecko/$id');

  @override
  Future<void> loadUrl(String url, bool useLegacyParser,
      {int offset = 0, void Function(String)? onMirror}) async {
    await unloadPage();
    if (_disposed) throw const VideoSourceCancelledException();
    final id = ++_sequence;
    _active = id;
    this.offset = offset;
    isVideoSourceLoaded = false;
    reportDiagnostic('engine', url, 'geckoview');
    _events(id).setMethodCallHandler((call) async {
      if (_active != id || _disposed || isVideoSourceLoaded) return;
      if (call.method == 'failed') {
        notifyVideoSourceError(
            const VideoSourceNotFoundException('Gecko page unavailable'));
        return;
      }
      final args = call.arguments;
      if (args is! Map) return;
      final src = args['url'];
      if (src is! String || src.length > 8192) return;
      if (!isVideoParserNetworkUrl(src) || isVideoParserAdUrl(src)) return;
      if (call.method == 'login' && Uri.parse(src).host == 'www.huazidm.com') {
        notifyVideoSourceError(
            const VideoSourceRejectedException('花子动漫提示此线路需要登录，请更换线路或来源'));
        return;
      }
      if (call.method == 'region') {
        notifyVideoSourceError(
            const VideoSourceRejectedException('此来源限制当前地区播放（HTTP 403），请更换来源'));
        return;
      }
      if (call.method == 'mirror') {
        if (isSameLmmEpisode(url, src)) onMirror?.call(src);
        return;
      }
      if (!useLegacyParser &&
          const {'hls403', 'hls404', 'hls410'}.contains(call.method)) {
        final status = call.method.substring(3);
        reportDiagnostic('hls_rejected', src, 'http=$status');
        // Give the page time to retry or select a different playlist.
        _rejectionTimer ??= Timer(const Duration(seconds: 3), () {
          if (_active != id || _disposed || isVideoSourceLoaded) return;
          notifyVideoSourceError(VideoSourceRejectedException(status == '403'
              ? '播放列表被服务器拒绝（HTTP 403），请更换线路或来源'
              : '播放列表不存在（HTTP $status），请更换线路或来源'));
        });
        return;
      }
      if (call.method == 'status') {
        final detail = args['detail'];
        if (detail is String) reportDiagnostic('gecko_page', src, detail);
        return;
      }
      String? media;
      String? playlist;
      if (call.method == 'frame') {
        media = embeddedVideoParserUrl(src);
        if (media == null) {
          final page = nestedVideoPageUrl(src, fromPlayerQuery: true);
          if (page != null) notifyNestedPageCandidate(page);
          return;
        }
      } else if (!useLegacyParser && call.method == 'playlist') {
        final body = args['playlist'];
        if (body is! String ||
            body.length > 2097152 ||
            !body.trimLeft().startsWith('#EXTM3U')) {
          return;
        }
        playlist = body;
        media = src;
      } else if (!useLegacyParser && call.method == 'media') {
        final page = nestedVideoPageUrl(src);
        if (page != null) {
          notifyNestedPageCandidate(page);
          return;
        }
        media = src;
      }
      if (media == null || Uri.parse(media).userInfo.isNotEmpty) return;
      isVideoSourceLoaded = true;
      notifyVideoSourceResolved(media, playlist: playlist);
    });
    await _channel.invokeMethod<void>('open', {'id': id, 'url': url});
  }

  @override
  Future<void> unloadPage() async {
    _rejectionTimer?.cancel();
    _rejectionTimer = null;
    final id = _active;
    if (id == null) return;
    _active = null;
    _events(id).setMethodCallHandler(null);
    await _channel.invokeMethod<void>('close', {'id': id});
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    try {
      await unloadPage();
    } finally {
      disposeEventControllers();
    }
  }
}
