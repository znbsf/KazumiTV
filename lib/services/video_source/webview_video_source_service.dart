import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart'
    show PlatformException, MissingPluginException;
import 'package:kazumi/services/platform/tv_mode.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/webview/video/impl/video_gecko_impl.dart';
import 'package:kazumi/services/video_source/response_playlist.dart';
import 'package:kazumi/services/video_source/parser_fallback_memory.dart';
import 'package:kazumi/services/logging/playback_trace.dart';
import 'package:kazumi/services/platform/webview_feature_service.dart';

import 'package:kazumi/webview/video/video_webview_controller.dart';
import 'package:kazumi/webview/video/video_parser_url.dart';
import 'package:kazumi/services/video_source/video_source_service.dart';

enum ParserOrder { systemOnly, systemFirst, geckoFirst }

/// 同一内核可跨集复用。切换内核前先卸页、取消订阅并销毁旧实例。
class WebViewVideoSourceService implements IVideoSourceService {
  WebViewVideoSourceService({
    VideoWebviewController Function()? controllerFactory,
    Future<ParserOrder> Function() parserOrder = _currentOrder,
    Future<bool> Function() prepareGecko = VideoGeckoImpl.prepare,
    VideoWebviewController Function() geckoFactory = VideoGeckoImpl.new,
    Future<void> Function() prepareFeatures = WebViewFeatureService.initialize,
    Duration cleanupTimeout = const Duration(seconds: 2),
    Duration nestedPageTimeout = const Duration(seconds: 10),
    PlaybackTraceSink? diagnosticSink,
    ParserFallbackMemory? fallbackMemory,
    void Function(String)? onParserNotice,
  })  : _prepareFeatures = prepareFeatures,
        _fallbackMemory = fallbackMemory,
        _onParserNotice = onParserNotice,
        _parserOrder = parserOrder,
        _prepareGecko = prepareGecko,
        _geckoFactory = geckoFactory,
        _nestedPageTimeout = nestedPageTimeout,
        _cleanupTimeout = cleanupTimeout,
        _diagnosticSink = diagnosticSink,
        _controllerFactory = controllerFactory;

  final VideoWebviewController Function()? _controllerFactory;
  final ParserFallbackMemory? _fallbackMemory;
  final void Function(String)? _onParserNotice;

  final Future<ParserOrder> Function() _parserOrder;
  final Future<bool> Function() _prepareGecko;
  final VideoWebviewController Function() _geckoFactory;
  bool _usingGecko = false;

  // A private GeckoSession cannot inherit the WebView proxy override.
  static bool get _proxyEnabled =>
      Platform.isAndroid &&
      TvMode.enabled &&
      GStorage.getSetting(SettingsKeys.proxyEnable);

  static Future<ParserOrder> _currentOrder() async {
    if (!Platform.isAndroid ||
        !TvMode.enabled ||
        _proxyEnabled ||
        !await VideoGeckoImpl.isAvailable()) {
      return ParserOrder.systemOnly;
    }
    return GStorage.getSetting(SettingsKeys.preferGecko)
        ? ParserOrder.geckoFirst
        : ParserOrder.systemFirst;
  }

  final Future<void> Function() _prepareFeatures;
  final Duration _cleanupTimeout;
  final Duration _nestedPageTimeout;
  final PlaybackTraceSink? _diagnosticSink;
  VideoWebviewController? _webview;
  StreamSubscription? _logSubscription;

  // 单个服务实例持有一个 WebView，因此解析任务按实例串行执行。
  // 下载并行通过多个服务实例实现。
  Future<void>? _resolveTail = Future<void>.value();
  _ResolveRequest? _activeRequest;

  final StreamController<String> _logController =
      StreamController<String>.broadcast();
  Stream<String> get onLog => _logController.stream;

  @override
  Future<VideoSource> resolve(
    String episodeUrl, {
    required bool useLegacyParser,
    int offset = 0,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final resolveTail = _resolveTail;
    if (resolveTail == null) {
      throw const VideoSourceCancelledException();
    }

    _activeRequest?.cancel();
    final request = _ResolveRequest();
    _activeRequest = request;

    final resolveFuture = resolveTail.then(
      (_) => _runResolve(
        request,
        episodeUrl,
        useLegacyParser: useLegacyParser,
        offset: offset,
        timeout: timeout,
      ),
    );

    _resolveTail = resolveFuture.then<void>((_) {}, onError: (_) {});
    return resolveFuture;
  }

  Future<VideoSource> _runResolve(
    _ResolveRequest request,
    String episodeUrl, {
    required bool useLegacyParser,
    required int offset,
    required Duration timeout,
  }) async {
    try {
      request.throwIfNotCurrent(_activeRequest);
      final revision = GStorage.parserPreferenceRevision;
      final preferred = await _parserOrder();
      request.throwIfNotCurrent(_activeRequest);
      final dual = preferred != ParserOrder.systemOnly;
      final memory = dual ? _fallbackMemory : null;
      final remembered = memory?.prefersBackup(episodeUrl) ?? false;
      final geckoFirst = (preferred == ParserOrder.geckoFirst) != remembered;
      final first = geckoFirst ? 'GeckoView' : '系统 WebView';
      final second = geckoFirst ? '系统 WebView' : 'GeckoView';
      if (dual) {
        _onParserNotice
            ?.call(remembered ? '沿用本站上次成功的 $first 解析' : '正在使用 $first 解析');
      }
      Future<VideoSource> attempt(bool gecko) async {
        request.throwIfNotCurrent(_activeRequest);
        if (_webview != null && _usingGecko != gecko) {
          await _retireWebview();
          request.throwIfNotCurrent(_activeRequest);
        }
        _usingGecko = gecko;
        // Bound the extra system attempt while retaining the full Gecko
        // budget for nested players. Single-engine builds are unchanged.
        const systemLimit = Duration(seconds: 6);
        final quickSystem = dual && !gecko && timeout > systemLimit;
        return _resolveEpisode(request, episodeUrl,
            useLegacyParser: useLegacyParser,
            offset: offset,
            systemBeforeGecko: dual && !geckoFirst && !gecko,
            timeout: quickSystem ? systemLimit : timeout);
      }

      try {
        return await attempt(geckoFirst);
      } catch (error) {
        request.throwIfNotCurrent(_activeRequest);
        if (!dual ||
            (!geckoFirst && _proxyEnabled) ||
            !(error is VideoSourceTimeoutException ||
                error is VideoSourceNotFoundException ||
                error is PlatformException ||
                error is MissingPluginException ||
                error is TimeoutException)) {
          rethrow;
        }
        final order =
            geckoFirst ? ParserOrder.geckoFirst : ParserOrder.systemFirst;
        PlaybackTrace('parser_fallback', sink: _diagnosticSink)
          ..event('retry',
              detail: 'order=${order.name} reason=${error.runtimeType}')
          ..finish('retry');
        _onParserNotice?.call('$first 解析失败，切换到 $second 重试');
        final result = await attempt(!geckoFirst);
        request.throwIfNotCurrent(_activeRequest);
        if (memory != null &&
            !_proxyEnabled &&
            await _parserOrder() == preferred &&
            revision == GStorage.parserPreferenceRevision) {
          request.throwIfNotCurrent(_activeRequest);
          try {
            await memory.record(episodeUrl, useBackup: !remembered);
          } catch (_) {
            // A preference write must never discard a resolved video.
            PlaybackTrace('parser_fallback', sink: _diagnosticSink)
                .finish('save_failed');
          }
        }
        request.throwIfNotCurrent(_activeRequest);
        return result;
      }
    } finally {
      if (identical(_activeRequest, request)) _activeRequest = null;
    }
  }

  Future<VideoSource> _resolveEpisode(
    _ResolveRequest request,
    String episodeUrl, {
    required bool useLegacyParser,
    required int offset,
    required bool systemBeforeGecko,
    required Duration timeout,
  }) async {
    final clock = Stopwatch()..start();
    final candidates = <String>{};
    final originalPage = Uri.tryParse(episodeUrl)?.removeFragment();
    try {
      return await _resolvePage(request, episodeUrl,
          useLegacyParser: useLegacyParser,
          offset: offset,
          timeout: timeout, onCandidate: (url) {
        final candidate = nestedVideoPageUrl(url);
        if (candidate != null &&
            Uri.parse(candidate).removeFragment() != originalPage &&
            candidates.length < 2) {
          candidates.add(candidate);
        }
        return candidates.length == 1 &&
            !useLegacyParser &&
            _nestedPageTimeout > Duration.zero &&
            (_webview is VideoGeckoImpl || systemBeforeGecko) &&
            isLmmWrapper(episodeUrl, candidates.single);
      });
    } catch (error) {
      request.throwIfNotCurrent(_activeRequest);
      if (error is! VideoSourceTimeoutException &&
          error is! VideoSourceNotFoundException) {
        rethrow;
      }
      final remaining = timeout + _nestedPageTimeout - clock.elapsed;
      if (candidates.length != 1 ||
          remaining <= Duration.zero ||
          _nestedPageTimeout <= Duration.zero) {
        rethrow;
      }
      final budget =
          remaining < _nestedPageTimeout ? remaining : _nestedPageTimeout;
      final page = candidates.single;
      // Only Gecko can follow the verified sibling on this wrapper.
      if (systemBeforeGecko &&
          !useLegacyParser &&
          isLmmWrapper(episodeUrl, page)) {
        rethrow;
      }
      final trace = PlaybackTrace('nested_page', sink: _diagnosticSink);
      trace.event('fallback',
          url: page,
          detail:
              'reason=${error.runtimeType} hop=1 timeoutMs=${budget.inMilliseconds}');
      try {
        // No recursive candidate collection. The only extra attempt is a
        // verified sibling of the same nested episode inside the original deadline.
        String? mirror;
        final allowMirror = !useLegacyParser && isLmmWrapper(episodeUrl, page);
        late final VideoSource source;
        try {
          source = await _resolvePage(request, page,
              useLegacyParser: useLegacyParser,
              offset: offset,
              onMirror: allowMirror ? (url) => mirror = url : null,
              timeout: budget);
        } on VideoSourceTimeoutException {
          request.throwIfNotCurrent(_activeRequest);
          final next = mirror;
          final left = timeout + _nestedPageTimeout - clock.elapsed;
          if (next == null || left <= Duration.zero) rethrow;
          trace.event('same_episode', url: next);
          source = await _resolvePage(request, next,
              useLegacyParser: false,
              offset: offset,
              timeout: left < _nestedPageTimeout ? left : _nestedPageTimeout);
        }
        trace.finish('resolved');
        return source;
      } catch (error) {
        trace.finish(
            error is VideoSourceCancelledException ? 'cancelled' : 'failed',
            error: error);
        rethrow;
      }
    }
  }

  Future<VideoSource> _resolvePage(
    _ResolveRequest request,
    String episodeUrl, {
    required bool useLegacyParser,
    required int offset,
    required Duration timeout,
    bool Function(String)? onCandidate,
    void Function(String)? onMirror,
  }) async {
    request.throwIfNotCurrent(_activeRequest);

    final trace = PlaybackTrace('parser', sink: _diagnosticSink);
    trace.event('initialize',
        url: episodeUrl,
        detail:
            'engine=${_usingGecko ? "gecko" : "system"} legacy=$useLegacyParser timeoutMs=${timeout.inMilliseconds}');
    StreamSubscription<VideoParserDiagnostic>? diagnosticSubscription;
    StreamSubscription<String>? candidateSubscription;
    Timer? handoff;
    final pageClock = Stopwatch()..start();
    var didStartLoad = false;
    Future<void>? loadFuture;
    StreamSubscription<VideoParserEvent>? parserSubscription;
    final parserResult = Completer<VideoParserEvent>();
    try {
      if (_usingGecko && _proxyEnabled) {
        throw const VideoSourceNotFoundException();
      }
      if (_webview == null) {
        // Probe only on first use. A cancelled request must not create a
        // controller when the process-wide feature result arrives later.
        final prepared = await Future.any<bool>([
          if (_usingGecko)
            _prepareGecko()
          else
            _prepareFeatures().then((_) => true),
          request.cancelled.then((_) => false),
        ]).timeout(timeout,
            onTimeout: () => throw VideoSourceTimeoutException(timeout));
        request.throwIfNotCurrent(_activeRequest);
        if (pageClock.elapsed >= timeout) {
          throw VideoSourceTimeoutException(timeout);
        }
        if (!prepared || (_usingGecko && _proxyEnabled)) {
          throw const VideoSourceNotFoundException('GeckoView unavailable');
        }
        final webview = _usingGecko
            ? _geckoFactory()
            : (_controllerFactory ??
                VideoWebviewControllerFactory.getController)();
        try {
          await Future.any<void>([
            webview.init(),
            request.cancelled
                .then<void>((_) => throw const VideoSourceCancelledException()),
          ]).timeout(timeout - pageClock.elapsed,
              onTimeout: () => throw VideoSourceTimeoutException(timeout));
        } catch (_) {
          try {
            await webview.dispose().timeout(_cleanupTimeout);
          } catch (_) {
            // A failed or unfinished controller is never reused.
          }
          rethrow;
        }
        _webview = webview;

        _logSubscription = webview.onLog.listen((log) {
          if (!_logController.isClosed) {
            _logController.add(log);
          }
        });
      }

      request.throwIfNotCurrent(_activeRequest);

      diagnosticSubscription = _webview!.onDiagnostic.listen((event) {
        if (request.isCurrent(_activeRequest)) {
          trace.event(event.stage, url: event.url, detail: event.detail);
        }
      });
      if (onCandidate != null) {
        candidateSubscription = _webview!.onNestedPageCandidate.listen((url) {
          if (!request.isCurrent(_activeRequest)) return;
          if (!onCandidate(url)) {
            handoff?.cancel();
            return;
          }
          // Leave a short grace period for a direct hit or conflicting iframe.
          handoff ??= Timer(const Duration(seconds: 2), () {
            if (request.isCurrent(_activeRequest) &&
                !parserResult.isCompleted) {
              parserResult.completeError(
                  const VideoSourceNotFoundException('Nested episode player'));
            }
          });
        });
      }

      // 广播流不会重放事件：iframe/原生拦截可能在 loadUrl 返回前
      // 已经给出 URL，因此必须先订阅，且订阅只属于当前解析请求。
      parserSubscription = _webview!.onVideoURLParser.listen(
        (event) {
          if (request.isCurrent(_activeRequest) && !parserResult.isCompleted) {
            parserResult.complete(event);
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          if (request.isCurrent(_activeRequest) && !parserResult.isCompleted) {
            parserResult.completeError(error, stackTrace);
          }
        },
        onDone: () {
          if (request.isCurrent(_activeRequest) && !parserResult.isCompleted) {
            parserResult.completeError(const VideoSourceNotFoundException());
          }
        },
      );

      didStartLoad = true;
      trace.event('load', url: episodeUrl);
      final controller = _webview!;
      loadFuture = Future<void>.sync(() {
        if (_usingGecko && _proxyEnabled) {
          throw const VideoSourceNotFoundException();
        }
        if (controller is VideoGeckoImpl && onMirror != null) {
          return controller.loadUrl(episodeUrl, useLegacyParser,
              offset: offset, onMirror: onMirror);
        }
        return controller.loadUrl(episodeUrl, useLegacyParser, offset: offset);
      });

      // 同时监听两个 Future 的错误，避免加载尚未返回时解析流错误
      // 成为未处理异常。期限覆盖加载与解析，防止加载不返回绕过超时。
      final loadedAndParsed = Future.wait<Object?>([
        loadFuture,
        parserResult.future,
      ], eagerError: true)
          .then((results) => results[1] as VideoParserEvent)
          .timeout(timeout - pageClock.elapsed,
              onTimeout: () => throw VideoSourceTimeoutException(timeout));
      final cancelFuture = request.cancelled.then<VideoParserEvent>((_) {
        throw const VideoSourceCancelledException();
      });
      final event = await Future.any([loadedAndParsed, cancelFuture]);

      request.throwIfNotCurrent(_activeRequest);

      var playbackUrl = event.url;
      if (event.playlist case final String playlist) {
        playbackUrl = await ResponsePlaylist.save(playlist, event.url).timeout(
            timeout - pageClock.elapsed,
            onTimeout: () => throw VideoSourceTimeoutException(timeout));
        request.throwIfNotCurrent(_activeRequest);
      }
      trace.event('resolved', url: event.url, detail: event.format.name);
      trace.finish('resolved');

      return VideoSource(
        url: playbackUrl,
        offset: event.offset,
        type: VideoSourceType.online,
        format: event.format,
      );
    } catch (e) {
      if (e is VideoSourceTimeoutException &&
          request.isCurrent(_activeRequest)) {
        try {
          await _webview?.captureParserSnapshot().timeout(_cleanupTimeout);
        } catch (_) {
          // Diagnostics cannot turn a bounded parser failure into another hang.
        }
      }
      if (e is VideoSourceCancelledException) {
        trace.finish('cancelled');
        rethrow;
      }
      if (!request.isCurrent(_activeRequest)) {
        trace.finish('superseded');
      } else {
        trace.finish(e is VideoSourceTimeoutException ? 'timeout' : 'failed',
            error: e);
      }
      request.throwIfNotCurrent(_activeRequest);
      rethrow;
    } finally {
      handoff?.cancel();
      await diagnosticSubscription?.cancel();
      await candidateSubscription?.cancel();
      await parserSubscription?.cancel();
      if (parserSubscription != null && !parserResult.isCompleted) {
        parserResult.completeError(const VideoSourceCancelledException());
      }
      if (didStartLoad) {
        // 取消时也要等旧加载命令收尾再卸页，下一请求才可使用同一
        // WebView；卸页期间的迟到事件已不再有本轮订阅。
        try {
          await loadFuture?.timeout(_cleanupTimeout);
        } on TimeoutException {
          await _retireWebview();
        } catch (_) {
          // 加载异常已由上面的等待路径处理；这里只等待命令收尾。
        }
        try {
          await _webview?.unloadPage().timeout(_cleanupTimeout);
        } catch (_) {
          await _retireWebview();
        }
      }
    }
  }

  @override
  void cancel() {
    _activeRequest?.cancel();
  }

  // A controller with unfinished native work must never be reused. Detach it
  // before disposal so late events cannot enter the next request's streams.
  Future<void> _retireWebview() async {
    final webview = _webview;
    _webview = null;
    await _logSubscription?.cancel();
    _logSubscription = null;
    try {
      await webview?.dispose().timeout(_cleanupTimeout);
    } catch (_) {
      // Native cleanup is best effort; the retired instance remains isolated.
    }
  }

  @override
  Future<void> dispose() async {
    final resolveTail = _resolveTail;
    _resolveTail = null;
    cancel();
    await resolveTail;
    _activeRequest = null;
    await _logSubscription?.cancel();
    _logSubscription = null;
    if (!_logController.isClosed) {
      await _logController.close();
    }
    await _webview?.dispose();
    _webview = null;
  }
}

class _ResolveRequest {
  final Completer<void> _cancelled = Completer<void>();

  Future<void> get cancelled => _cancelled.future;

  void cancel() {
    if (!_cancelled.isCompleted) {
      _cancelled.complete();
    }
  }

  void throwIfNotCurrent(_ResolveRequest? current) {
    if (!isCurrent(current)) {
      throw const VideoSourceCancelledException();
    }
  }

  bool isCurrent(_ResolveRequest? current) =>
      !_cancelled.isCompleted && identical(current, this);
}
