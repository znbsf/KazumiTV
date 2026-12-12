import 'dart:async';
import 'package:kazumi/utils/episode_url.dart';
import 'package:kazumi/bean/widget/bounded_log_buffer.dart';

import 'package:kazumi/bean/widget/tv_visuals.dart';
import 'package:canvas_danmaku/models/danmaku_content_item.dart';
import 'package:flutter/material.dart';
import 'package:flutter_mobx/flutter_mobx.dart';
import 'package:flutter_modular/flutter_modular.dart';
import 'package:mobx/mobx.dart' as mobx;
import 'package:screen_brightness_platform_interface/screen_brightness_platform_interface.dart';
import 'package:window_manager/window_manager.dart';

import 'package:kazumi/bean/appbar/drag_to_move_bar.dart' as dtb;
import 'package:kazumi/bean/dialog/adaptive_bottom_sheet.dart';
import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:kazumi/bean/widget/embedded_native_control_area.dart';
import 'package:kazumi/bean/widget/loading_indicator.dart';
import 'package:kazumi/pages/player/player_item_surface.dart';
import 'package:kazumi/pages/video/video_playback_failure.dart';
import 'package:kazumi/modules/download/download_module.dart';
import 'package:kazumi/pages/download/download_controller.dart';
import 'package:kazumi/pages/download/download_episode_sheet.dart';
import 'package:kazumi/pages/history/history_controller.dart';
import 'package:kazumi/pages/player/episode_comments_sheet.dart';
import 'package:kazumi/pages/player/player_controller.dart';
import 'package:kazumi/pages/player/player_item.dart';
import 'package:kazumi/pages/video/episode_selection_panel.dart';
import 'package:kazumi/pages/video/player_content_tabs.dart';
import 'package:kazumi/pages/video/video_controller.dart';
import 'package:kazumi/pages/video/playback_recovery_shortcuts.dart';
import 'package:kazumi/pages/video/video_playback_args.dart';
import 'package:kazumi/pages/info/info_controller.dart';
import 'package:kazumi/pages/info/source_sheet.dart';
import 'package:kazumi/pages/collect/collect_controller.dart';
import 'package:kazumi/services/player/source_switch.dart';
import 'package:kazumi/services/player/episode_identity.dart';
import 'package:kazumi/services/platform/display_mode_service.dart';
import 'package:kazumi/services/player/pip_utils.dart';
import 'package:kazumi/services/player/online_history_resume.dart';
import 'package:kazumi/services/player/timed_shutdown_service.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/utils/device.dart';
import 'package:kazumi/services/platform/tv_mode.dart';
import 'package:kazumi/bean/widget/tv_player_side_panel.dart';
import 'package:kazumi/bean/widget/tv_idle_dismiss.dart';

class VideoPage extends StatefulWidget {
  const VideoPage({
    super.key,
    required this.args,
    required this.playerController,
    required this.videoPageController,
    required this.historyController,
    required this.downloadController,
  });

  final VideoPlaybackArgs args;
  final PlayerController playerController;
  final VideoPageController videoPageController;
  final HistoryController historyController;
  final DownloadController downloadController;

  @override
  State<VideoPage> createState() => _VideoPageState();
}

class _VideoPageState extends State<VideoPage>
    with TickerProviderStateMixin, WindowListener {
  PlayerController get playerController => widget.playerController;
  VideoPageController get videoPageController => widget.videoPageController;
  bool _didInitializePlayback = false;
  bool _isClosing = false;
  bool _sourceSwitchOpen = false;
  HistoryController get historyController => widget.historyController;
  DownloadController get downloadController => widget.downloadController;
  late bool playResume;
  bool showDebugLog = false;
  final webviewLog = BoundedLogBuffer();
  StreamSubscription<String>? _logSubscription;
  final FocusNode keyboardFocus = FocusNode(
    debugLabel: 'Video player shortcut scope',
  );

  final _episodePanelKey = GlobalKey<EpisodeSelectionPanelState>();
  late AnimationController animation;
  late Animation<Offset> _rightOffsetAnimation;
  late Animation<double> _maskOpacityAnimation;
  late TabController tabController;

  bool _tabBodyTargetVisible = true;
  int _tabBodyAnimationRun = 0;
  int _tvTabBodyOpenRun = 0;

  late final bool disableAnimations;

  // Every argument is stable for this State. Reusing the instance lets the
  // page rebuild for the side panel, loading text or debug log without
  // rebuilding the whole player, which tracks its own observables.
  late final Widget _playerItem = PlayerItem(
    playerController: playerController,
    videoPageController: videoPageController,
    toggleMenu: _toggleTabBodyAnimated,
    showMenuImmediately: _showTabBodyImmediately,
    showEpisodeGuide: _showEpisodeGuide,
    selectSource: _selectSource,
    hideMenuImmediately: _hideTabBodyImmediately,
    changeEpisode: changeEpisode,
    onBackPressed: onBackPressed,
    exitPlayer: exitPlayer,
    keyboardFocus: keyboardFocus,
    disableAnimations: disableAnimations,
    pauseForTimedShutdown: pauseForTimedShutdown,
  );

  StreamSubscription<SyncPlayChatMessage>? _syncChatSubscription;
  late final mobx.ReactionDisposer _pipModeListener;

  static const Duration _offlinePlayerInitDelay = Duration(milliseconds: 400);
  static const Duration _sideTabAnimationDuration = Duration(milliseconds: 120);

  @override
  void initState() {
    super.initState();
    videoPageController.applyPlaybackArgs(widget.args);
    windowManager.addListener(this);

    videoPageController.isDesktopFullscreen();
    tabController = TabController(length: 2, vsync: this);
    animation = AnimationController(
      duration: _sideTabAnimationDuration,
      vsync: this,
    );
    _rightOffsetAnimation = Tween<Offset>(
      begin: const Offset(1.0, 0.0),
      end: const Offset(0.0, 0.0),
    ).animate(CurvedAnimation(parent: animation, curve: Curves.easeOut));
    _maskOpacityAnimation = Tween<double>(
      begin: 0.0,
      end: 1.0,
    ).animate(CurvedAnimation(parent: animation, curve: Curves.easeIn));

    playResume = GStorage.getSetting(SettingsKeys.playResume);
    disableAnimations = GStorage.getSetting(
      SettingsKeys.playerDisableAnimations,
    );
    _pipModeListener = mobx.reaction<bool>(
      (_) => videoPageController.isPip,
      (_) => _syncFullscreenWithWindowShape(),
    );
  }

  bool get _windowIsLandscape {
    final Size window = MediaQuery.sizeOf(context);
    return window.width > window.height;
  }

  // Fullscreen and picture-in-picture events can arrive in either order.
  void _syncFullscreenWithWindowShape() {
    if (isDesktop() || TvMode.enabled || videoPageController.isPip) {
      return;
    }
    final bool landscape = _windowIsLandscape;
    if (landscape && !videoPageController.isFullscreen) {
      _hideTabBodyImmediately();
      videoPageController.enterFullScreen();
    } else if (!landscape && videoPageController.isFullscreen) {
      videoPageController.exitFullScreen();
      _showTabBodyImmediately();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_didInitializePlayback) {
      return;
    }
    _didInitializePlayback = true;
    _initializePlayback();
  }

  void _initializePlayback() {
    if (videoPageController.isOfflineMode) {
      _initOfflineMode();
    } else {
      _initOnlineMode();
    }

    _syncChatSubscription = playerController.syncplay.chatStream.listen((
      event,
    ) {
      final localUsername =
          playerController.syncplay.syncplayController?.username ?? '';
      final String displayText = '${event.username}：${event.message}';

      if (playerController.danmaku.danmakuOn &&
          event.username != localUsername &&
          event.fromRemote) {
        playerController.danmaku.canvasController.addDanmaku(
          DanmakuContentItem(
            displayText,
            color: Colors.orange,
            isColorful: true,
            type: DanmakuItemType.bottom,
            extra: DateTime.now().millisecondsSinceEpoch,
          ),
        );
      }
    });
  }

  void _initOfflineMode() {
    final identity = videoPageController.currentHistoryIdentity;
    final args = widget.args;
    videoPageController.historyOffset = identity == null ||
            (args is OfflineVideoPlaybackArgs && args.recentCacheId != null)
        ? 0
        : videoPageController.getHistoryOffsetFor(identity);
    _showTabBodyImmediately();

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await Future.delayed(_offlinePlayerInitDelay);
      if (!mounted) {
        return;
      }

      await changeEpisode(
        videoPageController.selectedEpisode.episode,
        currentRoad: videoPageController.selectedEpisode.road,
        offset: videoPageController.historyOffset,
      );
    });
  }

  void _initOnlineMode() {
    videoPageController.historyOffset = 0;
    final args = widget.args;

    final resume = resolveOnlineHistoryResume(
      history: args is OnlineVideoPlaybackArgs && !args.allowHistoryResume
          ? null
          : historyController.getHistory(
              videoPageController.bangumiItem,
              videoPageController.currentPlugin.name,
            ),
      roads: videoPageController.roadList,
      baseUrl: videoPageController.currentPlugin.baseUrl,
      currentSrc: videoPageController.src,
      playResume: playResume,
    );
    if (resume != null) {
      videoPageController.resetEpisodeState(
        episode: resume.episode,
        road: resume.road,
      );
      videoPageController.historyOffset = resume.offset;
    }
    if (args is OnlineVideoPlaybackArgs) {
      final transfer = args.transfer;
      if (transfer != null &&
          transfer.matches(
            currentBangumiId: videoPageController.bangumiItem.id,
            currentPlugin: videoPageController.currentPlugin.name,
            currentSrc: videoPageController.src,
            roads: videoPageController.roadList,
            baseUrl: videoPageController.currentPlugin.baseUrl,
          )) {
        videoPageController.resetEpisodeState(
          episode: transfer.episode,
          road: transfer.road,
        );
        videoPageController.historyOffset = transfer.offset;
      }
    }
    _showTabBodyImmediately();

    _logSubscription = videoPageController.logStream.listen((log) {
      if (mounted) {
        webviewLog.add(log);
      }
    });

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      changeEpisode(
        videoPageController.selectedEpisode.episode,
        currentRoad: videoPageController.selectedEpisode.road,
        offset: videoPageController.historyOffset,
      );
    });
  }

  @override
  void dispose() {
    try {
      windowManager.removeListener(this);
    } catch (_) {}
    try {
      animation.dispose();
    } catch (_) {}
    try {
      _syncChatSubscription?.cancel();
    } catch (_) {}
    try {
      _logSubscription?.cancel();
    } catch (_) {}
    _pipModeListener();
    webviewLog.dispose();
    // Modular disposes the controller and its log subscription with the route.
    if (!isDesktop()) {
      try {
        ScreenBrightnessPlatform.instance.resetApplicationScreenBrightness();
      } catch (_) {}
    }
    DisplayModeService.unlockScreenRotation();
    keyboardFocus.dispose();
    tabController.dispose();
    TimedShutdownService().cancel();
    super.dispose();
  }

  @override
  void onWindowEnterFullScreen() {
    _hideTabBodyImmediately();
    videoPageController.handleOnEnterFullScreen();
  }

  @override
  void onWindowLeaveFullScreen() {
    videoPageController.handleOnExitFullScreen();
  }

  void hideDebugConsole() {
    setState(() {
      showDebugLog = false;
    });
  }

  void switchDebugConsole() {
    setState(() {
      showDebugLog = !showDebugLog;
    });
  }

  void clearWebviewLog() {
    webviewLog.clear();
  }

  Future<void> changeEpisode(
    int episode, {
    int currentRoad = 0,
    int offset = 0,
  }) async {
    if (!mounted || _isClosing) {
      return;
    }
    clearWebviewLog();
    hideDebugConsole();
    await videoPageController.changeEpisode(
      episode,
      currentRoad: currentRoad,
      offset: offset,
      playerController: playerController,
    );
  }

  void _resumeOnRoad(int road) {
    final target = videoPageController.recoveryOnRoad(road, playerController);
    if (target == null) {
      KazumiDialog.showToast(message: '无法确定同一集，请手动选集（从头播放）');
      return;
    }
    _closeTabBodyAnimated();
    changeEpisode(target.episode,
        currentRoad: target.road, offset: target.offset);
  }

  Future<void> _retryCurrentEpisode() async {
    if (!mounted || _isClosing) return;
    clearWebviewLog();
    hideDebugConsole();
    _closeTabBodyAnimated();
    await videoPageController.retryCurrentEpisode(
        playerController: playerController);
  }

  Future<void> _disableVideoCacheAndRetry() async {
    if (!mounted || _isClosing) return;
    try {
      await videoPageController.disableVideoCache();
    } catch (_) {
      KazumiDialog.showToast(message: '关闭视频缓存失败，请在设置中重试');
      return;
    }
    if (!mounted || _isClosing) return;
    if (videoPageController.isOfflineMode) {
      await exitPlayer();
      KazumiDialog.showToast(message: '视频缓存已关闭，请从番剧详情选择在线播放；已有缓存保留');
    } else {
      await _retryCurrentEpisode();
    }
  }

  void _showEpisodeGuide() {
    tabController.animateTo(0);
    _openTabBodyAnimated();
  }

  void _revealCurrentEpisode() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _episodePanelKey.currentState?.revealCurrentEpisode();
    });
  }

  bool get _isSideTabLayout => _windowIsLandscape;

  bool get _canAnimateSideTab =>
      mounted && _isSideTabLayout && !disableAnimations;

  void _openTabBodyAnimated() {
    _setTabBodyVisible(true, animated: true);
    _revealCurrentEpisode();
  }

  void _closeTabBodyAnimated() {
    _setTabBodyVisible(false, animated: true);
    keyboardFocus.requestFocus();
  }

  void _toggleTabBodyAnimated() {
    if (_tabBodyTargetVisible) {
      _closeTabBodyAnimated();
    } else {
      _openTabBodyAnimated();
    }
  }

  void _showTabBodyImmediately() {
    _setTabBodyVisible(true, animated: false);
    _revealCurrentEpisode();
  }

  void _hideTabBodyImmediately() {
    _setTabBodyVisible(false, animated: false);
  }

  void _setTabBodyVisible(bool visible, {required bool animated}) {
    if (TvMode.enabled &&
        visible &&
        !_tabBodyTargetVisible &&
        tabController.index != 0) {
      tabController.index = 0;
      // A retained TabBarView otherwise animates from comments and has no
      // episode state for this opening frame's post-frame reveal. Only bump
      // when the index changed: that notification applies the new key now,
      // not on some later rebuild that would drop the focused episode.
      _tvTabBodyOpenRun++;
    }
    if (TvMode.enabled && visible) {
      playerController.panel.showVideoController = false;
    }
    _tabBodyTargetVisible = visible;
    final int animationRun = ++_tabBodyAnimationRun;

    if (visible) {
      if (!videoPageController.showTabBody) {
        animation.value = 0.0;
        videoPageController.showTabBody = true;
      }
      if (_canAnimateSideTab && animated) {
        animation.forward(from: animation.value);
      } else {
        animation.value = 1.0;
      }
      return;
    }

    if (!videoPageController.showTabBody) {
      animation.value = 0.0;
      return;
    }

    if (_canAnimateSideTab && animated && animation.value > 0.0) {
      animation.reverse().whenComplete(() {
        if (!mounted || animationRun != _tabBodyAnimationRun) {
          return;
        }
        videoPageController.showTabBody = false;
        animation.value = 0.0;
      });
      return;
    }

    videoPageController.showTabBody = false;
    animation.value = 0.0;
  }

  void _syncTabBodyAnimationAfterLayout() {
    if (!_tabBodyTargetVisible) {
      if (!videoPageController.showTabBody) {
        animation.value = 0.0;
      }
      return;
    }
    if (!videoPageController.showTabBody) {
      animation.value = 0.0;
      return;
    }
    if (!_isSideTabLayout || disableAnimations) {
      animation.value = 1.0;
      return;
    }
    if (animation.value == 0.0 && animation.status != AnimationStatus.reverse) {
      animation.forward();
    }
  }

  void onBackPressed(BuildContext context) async {
    if (TvMode.enabled &&
        ModalRoute.of(context)?.willHandlePopInternally == true) {
      Navigator.of(context).pop();
      return;
    }
    if (KazumiDialog.observer.hasKazumiDialog) {
      KazumiDialog.dismiss();
      return;
    }
    if (TvMode.enabled && videoPageController.showTabBody) {
      _closeTabBodyAnimated();
      return;
    }
    if (TvMode.enabled && playerController.panel.showVideoController) {
      playerController.panel.showVideoController = false;
      keyboardFocus.requestFocus();
      return;
    }
    if (videoPageController.isPip && isDesktop()) {
      PipUtils.exitDesktopPIPWindow();
      videoPageController.isPip = false;
      return;
    }
    if (videoPageController.isFullscreen && !isTablet()) {
      _revealCurrentEpisode();
      await DisplayModeService.exitFullScreen();
      _hideTabBodyImmediately();
      videoPageController.isFullscreen = false;
      return;
    }
    if (videoPageController.isFullscreen) {
      await DisplayModeService.exitFullScreen();
      videoPageController.isFullscreen = false;
    }
    await exitPlayer();
  }

  Future<void> exitPlayer() async {
    if (_isClosing) return;
    _isClosing = true;
    if (videoPageController.isFullscreen) {
      await DisplayModeService.exitFullScreen();
      videoPageController.isFullscreen = false;
    }
    playerController.beginShutdown();
    if (mounted) context.pop();
  }

  void pauseForTimedShutdown() {
    if (playerController.playback.playing) {
      playerController.pause();
    }
  }

  @override
  Widget build(BuildContext context) {
    final bool isLandscape = _windowIsLandscape;
    _syncFullscreenWithWindowShape();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      _syncTabBodyAnimationAfterLayout();
    });
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (didPop) {
          return;
        }
        onBackPressed(context);
      },
      child: Observer(
        builder: (context) {
          final bool isPip = videoPageController.isPip;
          final bool videoFillsWindow = isLandscape || isPip;
          return PlaybackRecoveryShortcuts(
            enabled: !_isClosing &&
                (playerController.playback.loading ||
                    videoPageController.errorMessage != null),
            onBack: () => onBackPressed(context),
            child: Scaffold(
              appBar: null,
              body: SafeArea(
                top: !videoPageController.isFullscreen && !isPip,
                bottom: false,
                left: !videoPageController.isFullscreen && !isPip,
                right: !videoPageController.isFullscreen && !isPip,
                child: Stack(
                  alignment: Alignment.centerRight,
                  children: [
                    Column(
                      children: [
                        Flexible(
                          flex: videoFillsWindow ? 1 : 0,
                          child: Container(
                            color: Colors.black,
                            height: videoFillsWindow
                                ? MediaQuery.sizeOf(context).height
                                : MediaQuery.sizeOf(context).width * 9 / 16,
                            width: MediaQuery.sizeOf(context).width,
                            child: Focus(
                              focusNode: keyboardFocus,
                              descendantsAreFocusable: !TvMode.enabled ||
                                  !videoPageController.showTabBody,
                              // This node is the player's global shortcut
                              // receiver. TV controls may request it explicitly
                              // while the overlay is hidden, but it must not
                              // become an invisible stop between visible buttons.
                              skipTraversal: TvMode.enabled,
                              // On TV the episode rail owns initial focus while
                              // it is visible. PlayerItem is mounted later, once
                              // loading completes, and must not steal that focus.
                              autofocus: !TvMode.enabled ||
                                  !videoPageController.showTabBody,
                              child: playerBody,
                            ),
                          ),
                        ),
                        if (!videoFillsWindow) Expanded(child: tabBody),
                      ],
                    ),
                    if (isLandscape &&
                        videoPageController.showTabBody &&
                        !isPip) ...[
                      if (disableAnimations) ...[
                        sideTabMask,
                        sideTabBody,
                      ] else ...[
                        FadeTransition(
                          opacity: _maskOpacityAnimation,
                          child: sideTabMask,
                        ),
                        SlideTransition(
                          position: _rightOffsetAnimation,
                          child: sideTabBody,
                        ),
                      ],
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget get sideTabBody {
    final size = MediaQuery.sizeOf(context);
    final sideWidth = TvMode.enabled
        ? tvPlayerSidePanelWidth(size.width)
        : (!isDesktop() && !isTablet())
            ? size.height
            : (size.width / 3 > 420 ? 420.0 : size.width / 3);
    return SizedBox(
      height: MediaQuery.sizeOf(context).height,
      width: TvMode.enabled
          ? sideWidth
          : (!isDesktop() && !isTablet())
              ? MediaQuery.sizeOf(context).height
              : (MediaQuery.sizeOf(context).width / 3 > 420
                  ? 420
                  : MediaQuery.sizeOf(context).width / 3),
      child: TvMode.enabled
          ? ListenableBuilder(
              listenable: tabController,
              builder: (context, _) => TvIdleDismiss(
                enabled: _tabBodyTargetVisible && tabController.index == 0,
                onDismiss: _closeTabBodyAnimated,
                child: TvPlayerSidePanel(child: tabBody),
              ),
            )
          : Material(
              color: Theme.of(context).colorScheme.surface,
              borderRadius: const BorderRadiusDirectional.only(
                topStart: Radius.circular(28),
                bottomStart: Radius.circular(28),
              ),
              clipBehavior: Clip.antiAlias,
              child: (isDesktop() || isTablet()) ? tabBody : episodePanel,
            ),
    );
  }

  Widget get sideTabMask {
    return GestureDetector(
      onTap: _closeTabBodyAnimated,
      child: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            colors: [Colors.black.withValues(alpha: 0.5), Colors.transparent],
          ),
        ),
        width: double.infinity,
        height: double.infinity,
      ),
    );
  }

  Future<void> _selectSource() async {
    if (_sourceSwitchOpen || _isClosing || videoPageController.isOfflineMode) {
      return;
    }
    _sourceSwitchOpen = true;
    final focus = FocusManager.instance.primaryFocus;
    final revision = videoPageController.playbackRevision;
    final episode =
        videoPageController.resolveEpisode(videoPageController.playbackEpisode);
    final info = InfoController(inject<CollectController>())
      ..bangumiItem = videoPageController.bangumiItem;
    try {
      final prepared = await showAdaptiveBottomSheet<PreparedSourceSwitch>(
        context: context,
        tvWide: true,
        builder: (_) => SourceSheet(
          infoController: info,
          switchOrigin: SourceSwitchOrigin(
            episode: episode == null
                ? null
                : EpisodeIdentity(
                    title: episode.displayTitle, pageUrl: episode.pageUrl),
            offset: videoPageController.recoveryOffset(playerController),
          ),
        ),
      );
      if (!mounted || _isClosing || prepared == null) return;
      final switched = await videoPageController.switchSource(prepared,
          expectedRevision: revision, playerController: playerController);
      if (mounted && !_isClosing && !switched) {
        KazumiDialog.showToast(message: '换源未完成，可重试或选择其他播放源');
      }
    } finally {
      _sourceSwitchOpen = false;
      if (mounted && !_isClosing) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted ||
              _isClosing ||
              ModalRoute.of(context)?.isCurrent != true) {
            return;
          }
          if (focus?.context != null && focus!.canRequestFocus) {
            focus.requestFocus();
          } else if (keyboardFocus.context != null &&
              keyboardFocus.canRequestFocus) {
            keyboardFocus.requestFocus();
          }
        });
      }
    }
  }

  Widget get playerBody {
    final bool playerLoading = playerController.playback.loading;
    return Stack(
      children: [
        if (playerLoading &&
            !_isClosing &&
            videoPageController.errorMessage == null)
          Positioned.fill(
            child: IgnorePointer(
              child: ExcludeFocus(
                child: PlayerItemSurface(playerController: playerController),
              ),
            ),
          ),
        Positioned.fill(
          child: Stack(
            children: [
              if (!_isClosing &&
                  (videoPageController.loading ||
                      playerLoading ||
                      videoPageController.errorMessage != null))
                Container(
                  // Keep the underlying first-frame texture in the composed
                  // scene rather than fully occluding it during recovery.
                  color:
                      playerLoading && videoPageController.errorMessage == null
                          ? Colors.black.withValues(alpha: 0.99)
                          : Colors.black,
                  child: Observer(
                    builder: (context) {
                      final errorMessage = videoPageController.errorMessage;
                      if (errorMessage != null) {
                        return VideoPlaybackFailure(
                          message: errorMessage,
                          isOffline: videoPageController.isOfflineMode,
                          onRetry: _retryCurrentEpisode,
                          onDisableCache:
                              videoPageController.canDisableVideoCache
                                  ? _disableVideoCacheAndRetry
                                  : null,
                          onSelectEpisode: _showEpisodeGuide,
                          onSelectSource: _selectSource,
                        );
                      }
                      return Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            LoadingIndicator(
                              color: Theme.of(context)
                                  .colorScheme
                                  .tertiaryContainer,
                            ),
                            const SizedBox(height: 10),
                            Text(
                              videoPageController.loading
                                  ? '视频资源解析中'
                                  : '视频资源解析成功, 播放器加载中',
                              style: const TextStyle(color: Colors.white),
                            ),
                            const SizedBox(height: 16),
                            TextButton.icon(
                              onPressed: () =>
                                  videoPageController.cancelEpisodeLoad(
                                      playerController: playerController),
                              icon:
                                  const Icon(Icons.close, color: Colors.white),
                              label: const TvButtonText(
                                '取消加载',
                                color: Colors.white,
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              Visibility(
                visible: !_isClosing &&
                    (videoPageController.loading || playerLoading) &&
                    showDebugLog,
                child: Container(
                  color: Colors.black.withValues(alpha: 0.99),
                  child: Align(
                    alignment: Alignment.center,
                    child: ListenableBuilder(
                      listenable: webviewLog,
                      builder: (context, _) {
                        final lines = webviewLog.lines;
                        return ListView.builder(
                          shrinkWrap: true,
                          itemCount: lines.length,
                          itemBuilder: (context, index) {
                            return Text(
                              lines[index],
                              style: const TextStyle(color: Colors.white),
                              textAlign: TextAlign.center,
                            );
                          },
                        );
                      },
                    ),
                  ),
                ),
              ),
              Stack(
                children: [
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    child: EmbeddedNativeControlArea(
                      requireOffset: !videoPageController.isFullscreen,
                      child: Row(
                        children: [
                          IconButton(
                            icon: const Icon(
                              Icons.arrow_back,
                              color: Colors.white,
                            ),
                            onPressed: () => onBackPressed(context),
                          ),
                          const Expanded(
                            child: dtb.DragToMoveArea(
                              child: SizedBox(height: 40),
                            ),
                          ),
                          IconButton(
                            icon: const Icon(
                              Icons.refresh_outlined,
                              color: Colors.white,
                            ),
                            tooltip: '重试当前集',
                            onPressed: _retryCurrentEpisode,
                          ),
                          Visibility(
                            visible: MediaQuery.sizeOf(context).width >
                                MediaQuery.sizeOf(context).height,
                            child: IconButton(
                              onPressed: () {
                                _toggleTabBodyAnimated();
                              },
                              icon: Icon(
                                _tabBodyTargetVisible
                                    ? Icons.menu_open
                                    : Icons.menu_open_outlined,
                                color: Colors.white,
                              ),
                            ),
                          ),
                          IconButton(
                            icon: Icon(
                              showDebugLog
                                  ? Icons.bug_report
                                  : Icons.bug_report_outlined,
                              color: Colors.white,
                            ),
                            onPressed: () {
                              switchDebugConsole();
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        Positioned.fill(
          child: (playerController.playback.loading ||
                      videoPageController.errorMessage != null) &&
                  !_isClosing
              ? Container()
              : _playerItem,
        ),
      ],
    );
  }

  Widget get episodePanel => Observer(
        builder: (context) {
          final downloads = <String, DownloadEpisode>{};
          if (!videoPageController.isOfflineMode) {
            final record = downloadController.getRecordSnapshot(
              '${videoPageController.currentPlugin.name}_${videoPageController.bangumiItem.id}',
            );
            if (record != null) {
              for (final episode in record.episodes.values) {
                if (episode.episodePageUrl.isNotEmpty) {
                  downloads[episodeUrlKey(episode.episodePageUrl)] = episode;
                } else if (episode.road >= 0 &&
                    episode.road < videoPageController.roadList.length) {
                  // Older records have no URL; only match within their own road.
                  final urls = videoPageController.roadList[episode.road].data;
                  if (episode.episodeNumber > 0 &&
                      episode.episodeNumber <= urls.length) {
                    downloads[episodeUrlKey(urls[episode.episodeNumber - 1])] =
                        episode;
                  }
                }
              }
            }
          }
          return EpisodeSelectionPanel(
            key: _episodePanelKey,
            title: videoPageController.title,
            roads: videoPageController.roadList,
            selectedRoad: videoPageController.selectedEpisode.road,
            selectedEpisode: videoPageController.selectedEpisode.episode,
            downloads: downloads,
            isOffline: videoPageController.isOfflineMode,
            isPlaying: playerController.playback.playing &&
                !playerController.playback.loading &&
                !videoPageController.loading,
            disableAnimations: disableAnimations,
            seenEpisodes: historyController
                    .getHistory(
                      videoPageController.bangumiItem,
                      videoPageController.currentPlugin.name,
                    )
                    ?.progresses
                    .entries
                    .where((entry) => entry.value.progress > Duration.zero)
                    .map((entry) => entry.key)
                    .toSet() ??
                const {},
            onNativeBrowserOpening: () async {
              await playerController.pause();
            },
            onResumeRoad:
                videoPageController.isOfflineMode ? null : _resumeOnRoad,
            onEpisodeSelected: (episode, road) {
              if (!mounted || _isClosing) return;
              _closeTabBodyAnimated();
              clearWebviewLog();
              hideDebugConsole();
              videoPageController.selectEpisode(episode,
                  road: road, playerController: playerController);
            },
            onDownload: (road) => showAdaptiveBottomSheet<void>(
              context: context,
              builder: (context) => DownloadEpisodeSheet(
                road: road,
                videoPageController: videoPageController,
              ),
            ),
          );
        },
      );

  Widget get tabBody {
    final colors = Theme.of(context).colorScheme;
    final int episodeNum = videoPageController.commentsEpisode;

    return ColoredBox(
      color: TvMode.enabled ? Colors.transparent : colors.surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PlayerContentTabs(
            controller: tabController,
            onEpisodesSelected: _revealCurrentEpisode,
          ),
          Expanded(
            child: TabBarView(
              key: TvMode.enabled ? ValueKey(_tvTabBodyOpenRun) : null,
              controller: tabController,
              children: [
                episodePanel,
                EpisodeCommentsSheet(
                  episode: episodeNum,
                  selection: videoPageController.selectedEpisode,
                  videoPageController: videoPageController,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
