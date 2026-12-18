import 'dart:async';
import 'dart:convert';
import 'package:kazumi/services/player/recent_video_cache_service.dart';
import 'package:kazumi/services/player/recent_danmaku.dart';
import 'package:kazumi/services/video_source/video_source_format.dart';
import 'package:kazumi/services/video_source/resolved_source_cache.dart';
import 'package:flutter_modular/flutter_modular.dart';
import 'package:kazumi/modules/roads/road_module.dart';
import 'package:kazumi/pages/video/video_playback_args.dart';
import 'package:kazumi/pages/video/parser_notice.dart';
import 'package:kazumi/plugins/plugins.dart';
import 'package:kazumi/pages/history/history_controller.dart';
import 'package:kazumi/pages/player/player_controller.dart';
import 'package:kazumi/pages/player/controller/player_danmaku_controller.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/download/download_module.dart';
import 'package:kazumi/modules/history/history_module.dart';
import 'package:kazumi/repositories/download_repository.dart';
import 'package:kazumi/services/download/download_manager.dart';
import 'package:kazumi/services/video_source/services.dart';
import 'package:kazumi/bean/dialog/dialog_helper.dart';
import 'package:mobx/mobx.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:window_manager/window_manager.dart';
import 'package:kazumi/modules/bangumi/episode_item.dart';
import 'package:kazumi/modules/comments/comment_item.dart';
import 'package:kazumi/modules/comments/comment_response.dart';
import 'package:kazumi/request/apis/bangumi_api.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/utils/device.dart';
import 'package:kazumi/utils/episode_url.dart';
import 'package:kazumi/utils/media.dart';
import 'package:kazumi/utils/async_session.dart';
import 'package:kazumi/services/player/episode_identity.dart';
import 'package:kazumi/services/player/source_switch.dart';
import 'package:kazumi/services/platform/display_mode_service.dart';

part 'video_controller.g.dart';

class VideoPageController = _VideoPageController with _$VideoPageController;

class VideoEpisodeSelection {
  const VideoEpisodeSelection({
    required this.episode,
    required this.road,
  });

  final int episode;
  final int road;

  @override
  bool operator ==(Object other) {
    return other is VideoEpisodeSelection &&
        other.episode == episode &&
        other.road == road;
  }

  @override
  int get hashCode => Object.hash(episode, road);

  @override
  String toString() {
    return 'VideoEpisodeSelection(episode: $episode, road: $road)';
  }
}

abstract class _VideoPageController with Store implements Disposable {
  _VideoPageController(
    this.historyController,
    this.downloadRepository,
    this.downloadManager, {
    WebViewVideoSourceService? videoSourceService,
    ResolvedSourceCache? resolvedSourceCache,
    RecentVideoCacheService? recentCache,
  })  : _videoSourceService = videoSourceService,
        _recentCache = recentCache ?? RecentVideoCacheService.shared,
        _resolvedSourceCache =
            resolvedSourceCache ?? ResolvedSourceCache.shared;

  late BangumiItem bangumiItem;
  EpisodeInfo episodeInfo = EpisodeInfo.fromTemplate();

  @observable
  var episodeCommentsList = ObservableList<EpisodeCommentItem>();

  // Resolution state machine: [_beginEpisodeSwitch] enters the loading state;
  // [_finishLoading] and [_failLoading] are the only terminal transitions.
  // [_errorMessage] is non-null only in the failed state.
  @readonly
  bool _loading = true;

  @readonly
  String? _errorMessage;

  @observable
  VideoEpisodeSelection selectedEpisode =
      const VideoEpisodeSelection(episode: 1, road: 0);

  @observable
  VideoEpisodeSelection? playingEpisode;

  @observable
  int commentsEpisode = 1;

  @action
  void resetEpisodeState({int episode = 1, int road = 0}) {
    final selection = VideoEpisodeSelection(episode: episode, road: road);
    selectedEpisode = selection;
    playingEpisode = null;
    commentsEpisode = commentEpisodeForSelection(selection);
  }

  VideoEpisodeSelection get playbackEpisode =>
      playingEpisode ?? selectedEpisode;

  @observable
  bool isFullscreen = false;

  @observable
  bool isCommentsAscending = false;

  // Playback, automatic danmaku loading, and comment loading have separate
  // owners. Manual danmaku selection can cancel auto danmaku without touching
  // playback; comment refreshes never cancel playback.
  final AsyncSessionOwner _playbackSessions = AsyncSessionOwner();
  final AsyncSessionOwner _danmakuSessions = AsyncSessionOwner();
  final AsyncSessionOwner _commentSessions = AsyncSessionOwner();

  @observable
  bool isPip = false;

  @observable
  bool showTabBody = true;

  @observable
  int historyOffset = 0;

  @observable
  bool isOfflineMode = false;

  PlaybackHistoryIdentity? _playbackHistoryIdentity;
  final Map<int, DownloadEpisode> _offlineEpisodesByNumber = {};
  final Map<int, int> _offlineDisplayRoadToOriginalRoad = {};
  final Map<int, int> _offlineOriginalRoadToDisplayRoad = {};

  /// Title reported by the video source; may differ from [bangumiItem]'s.
  String title = '';

  String src = '';

  @observable
  var roadList = ObservableList<Road>();

  late Plugin currentPlugin;

  String _offlinePluginName = '';

  final HistoryController historyController;
  final IDownloadRepository downloadRepository;
  final IDownloadManager downloadManager;

  WebViewVideoSourceService? _videoSourceService;
  final ResolvedSourceCache _resolvedSourceCache;
  final RecentVideoCacheService _recentCache;
  RecentCacheLease? _cacheLease;
  String? _recentOfflineId;

  bool get canDisableVideoCache =>
      _cacheLease != null || _recentOfflineId != null;

  Future<void> disableVideoCache() async {
    await _recentCache.setEnabled(false);
  }

  Future<void> disableDanmakuByDefault(
      PlayerController playerController) async {
    _danmakuSessions.cancel();
    playerController.danmaku.finishDanmakuLoad(disableDanmaku: true);
    playerController.danmaku.clearAndInvalidateScheduledDanmakus();
    await GStorage.putSetting(SettingsKeys.danmakuEnabledByDefault, false);
  }

  void showDanmakuFailure(
      DanmakuLoadResult result, PlayerController playerController,
      {bool Function()? isCurrent}) {
    final revision = playbackRevision;
    final generation = playerController.danmaku.danmakuLoadGeneration;
    KazumiDialog.showToast(
      message: '${result.failureMessage}。关闭后，后续播放默认不再自动加载弹幕，可在播放控制栏重新开启。',
      showActionButton: true,
      actionLabel: '关闭弹幕并默认关闭',
      duration: const Duration(seconds: 10),
      isActionCurrent: () =>
          playbackRevision == revision &&
          generation == playerController.danmaku.danmakuLoadGeneration &&
          (isCurrent?.call() ?? true),
      onActionPressed: () {
        unawaited(disableDanmakuByDefault(playerController)
            .catchError((Object error) {
          KazumiDialog.showToast(message: '本次弹幕已关闭，但默认设置保存失败，请在设置中重试');
        }));
      },
    );
  }

  Future<void> _releaseCache() async {
    final lease = _cacheLease;
    _cacheLease = null;
    try {
      await lease?.release();
    } catch (_) {}
  }

  int _requestedOffset = 0;
  int _playbackRevision = 0;
  int get playbackRevision => _playbackRevision;
  bool _switchingSource = false;
  VideoSource? _lastResolvedSource;
  Map<String, String>? _lastResolvedHeaders;

  final StreamController<String> _logStreamController =
      StreamController<String>.broadcast();

  Stream<String> get logStream => _logStreamController.stream;

  StreamSubscription<String>? _logSubscription;

  /// Applies initial route arguments or a validated in-place source switch.
  @action
  void applyPlaybackArgs(VideoPlaybackArgs args) {
    switch (args) {
      case OnlineVideoPlaybackArgs():
        bangumiItem = args.bangumiItem;
        currentPlugin = args.plugin;
        title = args.title;
        src = args.src;
        roadList.clear();
        roadList.addAll(args.roads);
      case OfflineVideoPlaybackArgs():
        _recentOfflineId = args.recentCacheId;
        _initForOfflinePlayback(
          bangumiItem: args.bangumiItem,
          pluginName: args.pluginName,
          episodeNumber: args.episodeNumber,
          road: args.road,
          downloadedEpisodes: args.downloadedEpisodes,
        );
    }
  }

  @action
  void _initForOfflinePlayback({
    required BangumiItem bangumiItem,
    required String pluginName,
    required int episodeNumber,
    required int road,
    required List<DownloadEpisode> downloadedEpisodes,
  }) {
    this.bangumiItem = bangumiItem;
    _offlinePluginName = pluginName;
    title =
        bangumiItem.nameCn.isNotEmpty ? bangumiItem.nameCn : bangumiItem.name;
    isOfflineMode = true;
    _loading = false;

    _buildOfflineRoadList(downloadedEpisodes);

    final target = _findOfflineEpisodeByNumber(
      episodeNumber,
      preferredOriginalRoad: road,
    );
    final selected = VideoEpisodeSelection(
      episode: target?.listIndex ?? 1,
      road: target?.roadIndex ?? 0,
    );
    selectedEpisode = selected;
    playingEpisode = null;
    commentsEpisode = commentEpisodeForSelection(selected);
    final resolvedEpisode = _resolveOfflineEpisode(
      selected.episode,
      road: selected.road,
    );
    if (resolvedEpisode != null) {
      _setOfflineHistoryIdentity(resolvedEpisode);
    } else {
      _playbackHistoryIdentity = null;
    }
    KazumiLogger().i(
        'VideoPageController: initialized for offline playback, episode $episodeNumber (position: ${selected.episode})');
  }

  void _buildOfflineRoadList(List<DownloadEpisode> episodes) {
    final snapshot = buildOfflineRoadListSnapshot(episodes);
    roadList.clear();
    roadList.addAll(snapshot.roads);
    _offlineEpisodesByNumber.clear();
    _offlineEpisodesByNumber.addAll(snapshot.episodesByNumber);
    _offlineDisplayRoadToOriginalRoad.clear();
    _offlineDisplayRoadToOriginalRoad
        .addAll(snapshot.displayRoadToOriginalRoad);
    _offlineOriginalRoadToDisplayRoad.clear();
    _offlineOriginalRoadToDisplayRoad
        .addAll(snapshot.originalRoadToDisplayRoad);
  }

  String get offlinePluginName => _offlinePluginName;

  PlaybackHistoryIdentity? get currentHistoryIdentity =>
      _switchingSource ? null : _playbackHistoryIdentity;

  ({int listIndex, int roadIndex})? _findOfflineEpisodeByNumber(
    int episodeNumber, {
    required int preferredOriginalRoad,
  }) {
    if (episodeNumber == 0 || roadList.isEmpty) {
      return null;
    }
    final preferredDisplayRoad =
        _offlineOriginalRoadToDisplayRoad[preferredOriginalRoad];
    final roadIndices = <int>[
      if (preferredDisplayRoad != null) preferredDisplayRoad,
      for (var i = 0; i < roadList.length; i++)
        if (i != preferredDisplayRoad) i,
    ];
    for (final roadIndex in roadIndices) {
      final match = _findOfflineEpisodeInDisplayRoad(episodeNumber, roadIndex);
      if (match != null) {
        return match;
      }
    }
    return null;
  }

  ({int listIndex, int roadIndex})? _findOfflineEpisodeInDisplayRoad(
    int episodeNumber,
    int roadIndex,
  ) {
    if (roadIndex < 0 || roadIndex >= roadList.length) {
      return null;
    }
    final index = roadList[roadIndex].data.indexOf(episodeNumber.toString());
    if (index < 0) {
      return null;
    }
    return (listIndex: index + 1, roadIndex: roadIndex);
  }

  int getHistoryOffsetFor(PlaybackHistoryIdentity identity) {
    final playResume = GStorage.getSetting(SettingsKeys.playResume);
    if (playResume != true) {
      return 0;
    }
    return historyController
            .findProgress(
              identity.bangumiItem,
              identity.pluginName,
              identity.episodeNumber,
              entryKind: identity.entryKind,
            )
            ?.progress
            .inSeconds ??
        0;
  }

  void _setOnlineHistoryIdentity(EpisodeRef episode) {
    _playbackHistoryIdentity = PlaybackHistoryIdentity.online(
      bangumiItem: bangumiItem,
      pluginName: currentPlugin.name,
      episodeNumber: episode.historyEpisodeNumber,
      episodeTitle: episode.displayTitle,
      road: episode.originalRoadIndex,
      onlineBangumiSrc: src,
      episodePageUrl: episode.pageUrl,
    );
  }

  void _setOfflineHistoryIdentity(EpisodeRef episode) {
    _playbackHistoryIdentity = PlaybackHistoryIdentity.offline(
      bangumiItem: bangumiItem,
      pluginName: _offlinePluginName,
      episodeNumber: episode.historyEpisodeNumber,
      episodeTitle: episode.displayTitle,
      road: episode.originalRoadIndex,
      episodePageUrl: episode.pageUrl,
    );
  }

  EpisodeRef? _resolveOnlineEpisode(int episode, {int? road}) {
    final targetRoad = road ?? selectedEpisode.road;
    if (roadList.isEmpty || targetRoad < 0 || targetRoad >= roadList.length) {
      return null;
    }
    final roadData = roadList[targetRoad];
    final index = episode - 1;
    if (index < 0 ||
        index >= roadData.data.length ||
        index >= roadData.identifier.length) {
      return null;
    }
    final displayTitle = roadData.identifier[index];
    return EpisodeRef.online(
      listIndex: episode,
      roadIndex: targetRoad,
      displayTitle: displayTitle,
      pageUrl: roadData.data[index],
    );
  }

  EpisodeRef? _resolveOfflineEpisode(int episode, {int? road}) {
    final targetRoad = road ?? selectedEpisode.road;
    if (roadList.isEmpty || targetRoad < 0 || targetRoad >= roadList.length) {
      return null;
    }
    final roadData = roadList[targetRoad];
    final index = episode - 1;
    if (index < 0 ||
        index >= roadData.data.length ||
        index >= roadData.identifier.length) {
      return null;
    }
    final episodeNumber = int.tryParse(roadData.data[index]);
    if (episodeNumber == null) {
      return null;
    }
    final downloadEpisode = _offlineEpisodesByNumber[episodeNumber];
    final titleFromRoad = roadData.identifier[index];
    final episodeTitle = downloadEpisode?.episodeName.isNotEmpty == true
        ? downloadEpisode!.episodeName
        : (titleFromRoad.isNotEmpty ? titleFromRoad : '第$episodeNumber集');
    return EpisodeRef.offline(
      listIndex: episode,
      roadIndex: targetRoad,
      displayTitle: episodeTitle,
      pageUrl: downloadEpisode?.episodePageUrl ?? '',
      episodeNumber: downloadEpisode?.episodeNumber ?? episodeNumber,
      downloadTaskNumber: episodeNumber,
      originalRoadIndex: downloadEpisode?.road ??
          _offlineDisplayRoadToOriginalRoad[targetRoad] ??
          targetRoad,
    );
  }

  EpisodeRef? resolveEpisode(VideoEpisodeSelection selection) {
    return isOfflineMode
        ? _resolveOfflineEpisode(selection.episode, road: selection.road)
        : _resolveOnlineEpisode(selection.episode, road: selection.road);
  }

  int commentEpisodeForSelection(VideoEpisodeSelection selection) {
    final resolvedEpisode = resolveEpisode(selection);
    return resolvedEpisode?.danmakuEpisodeNumber ?? selection.episode;
  }

  /// Resets pre-switch state as a single transaction so observers see one
  /// notification instead of one per field.
  @action
  void _beginEpisodeSwitch(VideoEpisodeSelection selection) {
    final targetCommentsEpisode = commentEpisodeForSelection(selection);
    selectedEpisode = selection;
    playingEpisode = null;
    // The comments sheet only re-queries when [commentsEpisode] changes, so
    // resetting comment state here without changing it would blank the sheet
    // permanently.
    if (targetCommentsEpisode != commentsEpisode) {
      commentsEpisode = targetCommentsEpisode;
      _resetEpisodeComments();
    }
    _loading = true;
    _errorMessage = null;
  }

  @action
  void _applyResolvedSelection(EpisodeRef resolvedEpisode) {
    selectedEpisode = VideoEpisodeSelection(
      episode: resolvedEpisode.listIndex,
      road: resolvedEpisode.roadIndex,
    );
    commentsEpisode = commentEpisodeForSelection(selectedEpisode);
  }

  @action
  void _finishLoading() {
    _loading = false;
  }

  @action
  void _failLoading(String message) {
    _loading = false;
    _errorMessage = message;
  }

  /// A failed new episode must never inherit the previous player's position.
  int recoveryOffset(PlayerController playerController) {
    if (playingEpisode != selectedEpisode ||
        playerController.playback.playerDuration <= Duration.zero) {
      return _requestedOffset;
    }
    return episodeTransferOffset(
      position: playerController.playback.playerPosition,
      duration: playerController.playback.playerDuration,
    );
  }

  void _handlePlaybackFailure(
      String message, AsyncSession session, PlayerController playerController) {
    if (session.isStale) return;
    _requestedOffset = recoveryOffset(playerController);
    _playbackSessions.cancel();
    _danmakuSessions.cancel();
    playerController.danmaku.finishDanmakuLoad();
    playingEpisode = null;
    _failLoading('播放器加载失败：$message');
    unawaited(playerController.stop().catchError((Object error) {
      KazumiLogger().w('VideoPageController: failed to stop failed playback',
          error: error);
    }));
  }

  Future<void> retryCurrentEpisode({
    required PlayerController playerController,
  }) =>
      changeEpisode(
        selectedEpisode.episode,
        currentRoad: selectedEpisode.road,
        offset: recoveryOffset(playerController),
        playerController: playerController,
      );

  Future<void> selectEpisode(
    int episode, {
    required int road,
    required PlayerController playerController,
  }) async {
    if (selectedEpisode ==
        VideoEpisodeSelection(episode: episode, road: road)) {
      if (_errorMessage != null) {
        await retryCurrentEpisode(playerController: playerController);
      }
      return;
    }
    await changeEpisode(episode,
        currentRoad: road, playerController: playerController);
  }

  ({int episode, int road, int offset})? recoveryOnRoad(
      int road, PlayerController playerController) {
    final current =
        playingEpisode ?? (_errorMessage != null ? selectedEpisode : null);
    if (isOfflineMode ||
        _loading ||
        (playerController.playback.loading && _errorMessage == null) ||
        current == null ||
        road < 0 ||
        road >= roadList.length ||
        current.road < 0 ||
        current.road >= roadList.length) {
      return null;
    }
    final identity = episodeIdentityForRoad(
        roadList[current.road], current.episode,
        baseUrl: currentPlugin.baseUrl);
    final match = identity == null
        ? null
        : matchingEpisodeIdentity(
            identity,
            episodeIdentitiesForRoad(roadList[road],
                baseUrl: currentPlugin.baseUrl));
    if (match == null) return null;
    return (
      episode: match + 1,
      road: road,
      offset: recoveryOffset(playerController)
    );
  }

  Future<void> cancelEpisodeLoad({
    required PlayerController playerController,
  }) async {
    _playbackRevision++;
    _requestedOffset = recoveryOffset(playerController);
    _playbackSessions.cancel();
    _danmakuSessions.cancel();
    _videoSourceService?.cancel();
    playerController.danmaku.finishDanmakuLoad();
    playingEpisode = null;
    _failLoading('已取消加载，可重试当前集或选择其他线路');
    await playerController.stop();
    await _releaseCache();
  }

  /// The picker resolves first; this commits in the existing route scope.
  /// If native initialization fails, restore the previous source and identity.
  Future<bool> switchSource(
    PreparedSourceSwitch prepared, {
    required int expectedRevision,
    required PlayerController playerController,
  }) async {
    final args = prepared.args;
    final transfer = args.transfer;
    if (_switchingSource ||
        isOfflineMode ||
        expectedRevision != playbackRevision ||
        transfer == null ||
        prepared.source.url.trim().isEmpty ||
        args.bangumiItem.id != bangumiItem.id ||
        !transfer.matches(
            currentBangumiId: bangumiItem.id,
            currentPlugin: args.plugin.name,
            currentSrc: args.src,
            roads: args.roads,
            baseUrl: args.plugin.baseUrl)) {
      return false;
    }
    final previous = OnlineVideoPlaybackArgs(
        bangumiItem: bangumiItem,
        plugin: currentPlugin,
        title: title,
        src: src,
        roads: roadList.toList());
    final previousSelection = selectedEpisode;
    final previousPlaying = playingEpisode;
    final previousIdentity = _playbackHistoryIdentity;
    final previousError = _errorMessage;
    final previousSource = _lastResolvedSource;
    final previousHeaders = _lastResolvedHeaders;
    final previousOffset = recoveryOffset(playerController);
    final wasPlaying = playerController.playback.playing;
    _switchingSource = true;
    final revision = playbackRevision + 1;
    try {
      applyPlaybackArgs(args);
      try {
        await changeEpisode(transfer.episode,
            currentRoad: transfer.road,
            offset: transfer.offset,
            preparedSource: prepared.source,
            preparedHeaders: prepared.headers,
            playerController: playerController);
      } catch (error) {
        if (playbackRevision == revision) _failLoading('新源加载失败：$error');
      }
      if (playbackRevision != revision) return false;
      if (playingEpisode != null && _errorMessage == null) return true;
      applyPlaybackArgs(previous);
      _playbackHistoryIdentity = previousIdentity;
      if (previousPlaying != null && previousSource != null) {
        try {
          await changeEpisode(previousPlaying.episode,
              currentRoad: previousPlaying.road,
              offset: previousOffset,
              preparedSource: VideoSource(
                  url: previousSource.url,
                  offset: previousOffset,
                  type: previousSource.type,
                  format: previousSource.format),
              preparedHeaders: previousHeaders,
              playerController: playerController);
          if (!wasPlaying && playbackRevision == revision + 1) {
            await playerController.pause(enableSync: false);
          }
        } catch (error) {
          if (playbackRevision == revision + 1) {
            _failLoading('原源恢复失败，请重试：$error');
          }
        }
      } else {
        resetEpisodeState(
            episode: previousSelection.episode, road: previousSelection.road);
        playingEpisode = previousPlaying;
        _requestedOffset = previousOffset;
        _lastResolvedSource = previousSource;
        _lastResolvedHeaders = previousHeaders;
        _failLoading(previousError ?? '新源加载失败，请重试当前集或重新选源');
        // There was no previous media to reopen. A partially initialized target
        // must not keep playing underneath the restored error surface.
        try {
          await playerController.stop();
        } catch (error) {
          KazumiLogger().w(
              'VideoPageController: failed to stop source candidate',
              error: error);
        }
      }
      return false;
    } finally {
      _switchingSource = false;
    }
  }

  Future<void> changeEpisode(
    int episode, {
    int currentRoad = 0,
    int offset = 0,
    required PlayerController playerController,
    VideoSource? preparedSource,
    Map<String, String>? preparedHeaders,
  }) async {
    _playbackRevision++;
    final session = _playbackSessions.begin();
    final selection = VideoEpisodeSelection(
      episode: episode,
      road: currentRoad,
    );
    _requestedOffset = offset;
    _beginEpisodeSwitch(selection);
    _danmakuSessions.cancel();
    playerController.danmaku.finishDanmakuLoad();
    _videoSourceService?.cancel();

    await playerController.stop();
    if (session.isStale) {
      return;
    }
    await _releaseCache();
    if (session.isStale) return;

    if (isOfflineMode) {
      await _changeOfflineEpisode(
        selection,
        offset,
        session: session,
        playerController: playerController,
      );
      return;
    }

    final resolvedEpisode = _resolveOnlineEpisode(episode, road: currentRoad);
    if (resolvedEpisode == null) {
      KazumiLogger().e(
          'VideoPageController: failed to resolve online episode. road=$currentRoad, episode=$episode');
      _failLoading('集数解析失败');
      return;
    }

    _applyResolvedSelection(resolvedEpisode);
    _setOnlineHistoryIdentity(resolvedEpisode);

    KazumiLogger()
        .i('VideoPageController: changed to ${resolvedEpisode.displayTitle}');
    final urlItem = normalizeEpisodeUrl(
      currentPlugin.baseUrl,
      resolvedEpisode.pageUrl,
    );

    await _resolveWithVideoSourceService(
      urlItem,
      offset,
      preparedSource: preparedSource,
      preparedHeaders: preparedHeaders,
      resolvedEpisode: resolvedEpisode,
      session: session,
      playerController: playerController,
    );
  }

  Future<void> _changeOfflineEpisode(
    VideoEpisodeSelection selection,
    int offset, {
    required AsyncSession session,
    required PlayerController playerController,
  }) async {
    final resolvedEpisode =
        _resolveOfflineEpisode(selection.episode, road: selection.road);
    if (resolvedEpisode == null) {
      KazumiLogger().e(
          'VideoPageController: failed to resolve offline episode. road=${selection.road}, episode=${selection.episode}');
      _failLoading('集数解析失败');
      return;
    }

    RecentCacheLease? cached;
    if (_recentOfflineId != null) {
      cached = await _recentCache.openOffline(_recentOfflineId!);
      if (session.isStale) {
        await cached?.release();
        return;
      }
      _cacheLease = cached;
    }
    final localPath = _recentOfflineId != null
        ? cached?.url
        : _getLocalVideoPath(
            bangumiItem.id,
            _offlinePluginName,
            resolvedEpisode.downloadTaskNumber ??
                resolvedEpisode.historyEpisodeNumber,
          );
    if (localPath == null) {
      _failLoading(_recentOfflineId == null ? '该集数未下载' : '该集缓存不完整或已被清理');
      return;
    }
    _applyResolvedSelection(resolvedEpisode);
    _setOfflineHistoryIdentity(resolvedEpisode);
    if (session.isStale) {
      return;
    }
    _finishLoading();
    final resolvedOffset = offset > 0
        ? offset
        : cached != null
            ? RecentVideoCacheService.resumeOffset(cached.metadata,
                playResume: GStorage.getSetting(SettingsKeys.playResume))
            : getHistoryOffsetFor(_playbackHistoryIdentity!);
    _requestedOffset = resolvedOffset;

    KazumiLogger().i(
        'VideoPageController: offline episode changed to ${resolvedEpisode.historyEpisodeNumber} (index: ${selection.episode}), path: $localPath');

    final historyIdentity = _playbackHistoryIdentity!;
    final params = PlaybackInitParams(
      videoUrl: localPath,
      offset: resolvedOffset,
      isLocalPlayback: true,
      loopbackCache: cached != null,
      bangumiId: bangumiItem.id,
      pluginName: _offlinePluginName,
      episode: resolvedEpisode.listIndex,
      danmakuEpisodeNumber: cached?.metadata['danmakuEpisode'] as int? ??
          resolvedEpisode.danmakuEpisodeNumber,
      pageUrl: resolvedEpisode.pageUrl,
      sortNumber: resolvedEpisode.sortNumber,
      httpHeaders: {},
      adBlockerEnabled: cached?.metadata['adBlocker'] == true,
      episodeTitle: resolvedEpisode.displayTitle,
      referer: '',
      currentRoad: resolvedEpisode.roadIndex,
      coverUrl: bangumiItem.images['large'],
      bangumiName:
          bangumiItem.nameCn.isNotEmpty ? bangumiItem.nameCn : bangumiItem.name,
      onHistoryProgress: (position, duration) => cached != null
          ? _recentCache.progress(
              cached.id, position.inSeconds, duration.inSeconds)
          : historyController.updateHistory(historyIdentity, position,
              duration: duration),
      onPlaybackError: (message) =>
          _handlePlaybackFailure(message, session, playerController),
    );

    final initialized = await playerController.init(params);
    if (session.isActive && initialized) {
      if (cached != null) KazumiDialog.showToast(message: '正在播放本地视频缓存');
      playingEpisode = selection;
      unawaited(_loadPlaybackDanmaku(playerController, params, session));
    } else if (session.isActive) {
      _failLoading('本地视频加载失败，请重试或选择其他集数');
      _playbackSessions.cancel();
    }
  }

  Future<void> _loadPlaybackDanmaku(
    PlayerController playerController,
    PlaybackInitParams params,
    AsyncSession session,
  ) async {
    final danmakuSession = _danmakuSessions.begin();
    if (!GStorage.getSetting(SettingsKeys.danmakuEnabledByDefault)) {
      playerController.danmaku.finishDanmakuLoad(disableDanmaku: true);
      playerController.danmaku.clearAndInvalidateScheduledDanmakus();
      return;
    }
    playerController.danmaku.beginDanmakuLoad();
    final cacheId = _cacheLease?.id;
    final generation =
        cacheId == null ? null : playerController.danmaku.danmakuLoadGeneration;
    try {
      Future<DanmakuLoadResult> fresh() => cacheId != null
          ? playerController.danmaku
              .fetchLatestDanmaku(params.bangumiId, params.danmakuEpisodeNumber)
          : playerController.danmaku.fetchDanmaku(
              params.bangumiId,
              params.pluginName,
              params.danmakuEpisodeNumber,
              downloadTaskNumber: downloadRepository
                  .getEpisodeByUrl(
                      params.bangumiId, params.pluginName, params.pageUrl)
                  ?.taskNumber,
            );
      final (result, fromCache) = cacheId == null
          ? (await fresh(), false)
          : await loadRecentDanmaku(
              fresh: fresh,
              cached: () async {
                final saved = await _recentCache.readDanmaku(cacheId);
                return saved == null
                    ? null
                    : DanmakuLoadResult.success(
                        danmakus: saved.$1, bangumiID: saved.$2);
              },
              // New responses live in the independent API cache. Keep reading
              // old attached copies for offline compatibility, without adding
              // duplicate data to the video quota.
              save: (_) async {},
              isCurrent: () =>
                  session.isActive &&
                  danmakuSession.isActive &&
                  generation == playerController.danmaku.danmakuLoadGeneration,
              deduplicate:
                  GStorage.getSetting(SettingsKeys.danmakuDeduplication));
      if (session.isActive && danmakuSession.isActive) {
        if (result.hasDanmakus) {
          if (fromCache) KazumiDialog.showToast(message: '未获取到最新弹幕，正在使用该集缓存弹幕');
          final bool enableDanmaku =
              GStorage.getSetting(SettingsKeys.danmakuEnabledByDefault);
          playerController.danmaku.applyDanmakuLoad(
            result,
            enableDanmaku: enableDanmaku,
          );
        } else {
          playerController.danmaku.applyUnavailableDanmakuLoad(result);
          if (result.isFailed) {
            showDanmakuFailure(result, playerController,
                isCurrent: () => session.isActive && danmakuSession.isActive);
          }
        }
      }
    } on DanmakuLoadCancelled {
      // A retired load must neither replace the new load nor prompt a retry.
      return;
    } catch (e) {
      if (session.isActive && danmakuSession.isActive) {
        playerController.danmaku.finishDanmakuLoad(disableDanmaku: true);
        showDanmakuFailure(
            DanmakuLoadResult.failed(bangumiID: 0, error: e), playerController,
            isCurrent: () => session.isActive && danmakuSession.isActive);
      }
      KazumiLogger().w('VideoPageController: failed to load danmaku', error: e);
    }
  }

  void cancelAutomaticDanmakuLoad() {
    _danmakuSessions.cancel();
  }

  String? _getLocalVideoPath(
      int bangumiId, String pluginName, int episodeNumber) {
    final episode =
        downloadRepository.getEpisode(bangumiId, pluginName, episodeNumber);
    return downloadManager.getLocalVideoPath(episode);
  }

  Future<void> _resolveWithVideoSourceService(
    String url,
    int offset, {
    VideoSource? preparedSource,
    Map<String, String>? preparedHeaders,
    required EpisodeRef resolvedEpisode,
    required AsyncSession session,
    required PlayerController playerController,
  }) async {
    final forceAdBlocker = GStorage.getSetting(SettingsKeys.forceAdBlocker);
    final adBlocker = forceAdBlocker || currentPlugin.adBlocker;
    final identity = jsonEncode([
      bangumiItem.id,
      currentPlugin.name,
      currentPlugin.baseUrl,
      resolvedEpisode.roadIndex,
      episodeUrlKey(url),
      adBlocker
    ]);
    var cached = await _recentCache.find(identity);
    if (session.isStale) {
      await cached?.release();
      return;
    }
    _cacheLease = cached;
    _videoSourceService ??= playbackResolver();

    await _logSubscription?.cancel();
    _logSubscription = _videoSourceService!.onLog.listen((log) {
      if (!_logStreamController.isClosed) {
        _logStreamController.add(log);
      }
    });

    final cacheKey = jsonEncode([
      bangumiItem.id,
      currentPlugin.toJson(),
      resolvedEpisode.roadIndex,
      resolvedEpisode.listIndex,
      url,
    ]);
    final requestHeaders = Map<String, String>.unmodifiable(
        preparedHeaders ?? currentPlugin.buildHttpHeaders());
    try {
      final attempt = cached != null
          ? ResolvedSourceAttempt(
              VideoSource(
                  url: cached.url,
                  offset: offset,
                  type: VideoSourceType.cached,
                  format: cached.url.endsWith('.m3u8')
                      ? VideoSourceFormat.hls
                      : VideoSourceFormat.auto),
              const {},
              fromCache: false)
          : preparedSource != null
              ? ResolvedSourceAttempt(preparedSource, requestHeaders,
                  fromCache: false)
              : await _resolvedSourceCache.resolve(
                  key: cacheKey,
                  offset: offset,
                  headers: requestHeaders,
                  isCurrent: () => session.isActive,
                  fresh: () => _videoSourceService!.resolve(
                    url,
                    useLegacyParser: currentPlugin.useLegacyParser,
                    offset: offset,
                  ),
                );
      final source = attempt.source;

      if (session.isStale) {
        return;
      }
      if (attempt.fromCache) {
        KazumiLogger().i(
            'VideoPageController: parser failed; trying one '
            'recent first-frame-confirmed address for the same episode',
            forceLog: true);
      }
      _finishLoading();
      KazumiLogger()
          .i('VideoPageController: resolved video URL: ${source.url}');

      cached ??= await _recentCache.prepare(
          identity: identity,
          url: source.url,
          headers: attempt.headers,
          adBlocker: adBlocker,
          hls: source.format == VideoSourceFormat.hls ||
              Uri.tryParse(source.url)?.path.toLowerCase().endsWith('.m3u8') ==
                  true,
          metadata: {
            'bangumiId': bangumiItem.id,
            'title': bangumiItem.nameCn.isNotEmpty
                ? bangumiItem.nameCn
                : bangumiItem.name,
            'pluginName': currentPlugin.name,
            'episode': resolvedEpisode.historyEpisodeNumber,
            'episodeTitle': resolvedEpisode.displayTitle,
            'road': resolvedEpisode.roadIndex,
            'danmakuEpisode': resolvedEpisode.danmakuEpisodeNumber
          });
      if (session.isStale) {
        await cached?.release();
        return;
      }
      _cacheLease = cached;

      final historyIdentity = _playbackHistoryIdentity!;
      var historyAccepted = false;
      final params = PlaybackInitParams(
        videoUrl: cached?.url ?? source.url,
        offset: source.offset,
        isLocalPlayback: cached?.offline ?? false,
        loopbackCache: cached != null,
        videoSourceFormat: source.format,
        bangumiId: bangumiItem.id,
        pluginName: currentPlugin.name,
        episode: resolvedEpisode.listIndex,
        danmakuEpisodeNumber: resolvedEpisode.danmakuEpisodeNumber,
        pageUrl: resolvedEpisode.pageUrl,
        sortNumber: resolvedEpisode.sortNumber,
        httpHeaders: cached != null ? const {} : attempt.headers,
        adBlockerEnabled: adBlocker,
        episodeTitle: resolvedEpisode.displayTitle,
        referer: attempt.headers['referer'] ?? '',
        currentRoad: resolvedEpisode.roadIndex,
        coverUrl: bangumiItem.images['large'],
        bangumiName: bangumiItem.nameCn.isNotEmpty
            ? bangumiItem.nameCn
            : bangumiItem.name,
        onHistoryProgress: (position, duration) async {
          if (!_switchingSource && historyAccepted) {
            await historyController.updateHistory(historyIdentity, position,
                duration: duration);
            if (cached != null) {
              try {
                await _recentCache.progress(
                    cached.id, position.inSeconds, duration.inSeconds);
              } catch (_) {/* Cache bookkeeping must not lose history. */}
            }
          }
        },
        onPlaybackError: (message) {
          if (session.isActive) _resolvedSourceCache.invalidate(cacheKey);
          _handlePlaybackFailure(message, session, playerController);
        },
      );

      final initialized = await playerController.init(params);
      if (session.isActive && initialized) {
        if (cached?.offline == true) {
          KazumiDialog.showToast(message: '正在播放本地视频缓存');
        }
        historyAccepted = true;
        _lastResolvedSource = source;
        _lastResolvedHeaders = attempt.headers;
        final output = playerController.playback.videoController;
        if (output != null && preparedSource == null && cached == null) {
          unawaited(_resolvedSourceCache.rememberAfterFirstFrame(
            key: cacheKey,
            attempt: attempt,
            firstFrame: output.waitUntilFirstFrameRendered,
            isCurrent: () =>
                session.isActive &&
                identical(output, playerController.playback.videoController) &&
                _errorMessage == null,
          ));
        }
        playingEpisode = VideoEpisodeSelection(
          episode: resolvedEpisode.listIndex,
          road: resolvedEpisode.roadIndex,
        );
        unawaited(_loadPlaybackDanmaku(playerController, params, session));
      } else if (session.isActive) {
        _resolvedSourceCache.invalidate(cacheKey);
        _failLoading('视频已解析，但播放器加载失败。请重试当前集或更换线路');
        _playbackSessions.cancel();
      }
    } on VideoSourceRejectedException catch (e) {
      if (!session.isStale) _failLoading(e.message);
    } on VideoSourceTimeoutException {
      if (session.isStale) {
        return;
      }
      _failLoading('视频解析超时，请重试');
    } on VideoSourceCancelledException {
      KazumiLogger().i('VideoPageController: video URL resolution cancelled');
    } catch (e) {
      if (session.isStale) {
        return;
      }
      _failLoading('视频解析失败：${e.toString()}');
    }
  }

  void _resetEpisodeComments() {
    _commentSessions.cancel();
    episodeInfo.reset();
    episodeCommentsList.clear();
  }

  Future<bool> queryBangumiEpisodeCommentsByID(int id, int episode) async {
    final session = _commentSessions.begin();
    final EpisodeInfo latestEpisodeInfo;
    try {
      latestEpisodeInfo = await BangumiApi.getBangumiEpisodeByID(id, episode);
    } catch (_) {
      if (session.isStale) {
        return false;
      }
      rethrow;
    }
    if (session.isStale) {
      return false;
    }
    final EpisodeCommentResponse value;
    try {
      value =
          await BangumiApi.getBangumiCommentsByEpisodeID(latestEpisodeInfo.id);
    } catch (_) {
      if (session.isStale) {
        return false;
      }
      rethrow;
    }
    if (session.isStale) {
      return false;
    }
    final commentsList = value.commentList;
    if (!isCommentsAscending) {
      commentsList
          .sort((a, b) => b.comment.createdAt.compareTo(a.comment.createdAt));
    } else {
      commentsList
          .sort((a, b) => a.comment.createdAt.compareTo(b.comment.createdAt));
    }
    _applyEpisodeComments(episode, latestEpisodeInfo, commentsList);
    KazumiLogger().i(
        'VideoPageController: loaded comments list length ${episodeCommentsList.length}');
    return true;
  }

  @action
  void _applyEpisodeComments(
    int episode,
    EpisodeInfo info,
    List<EpisodeCommentItem> comments,
  ) {
    commentsEpisode = episode;
    episodeInfo = info;
    episodeCommentsList = ObservableList.of(comments);
  }

  @action
  void toggleSortOrder() {
    isCommentsAscending = !isCommentsAscending;
    episodeCommentsList.sort(
      (a, b) => isCommentsAscending
          ? a.comment.createdAt.compareTo(b.comment.createdAt)
          : b.comment.createdAt.compareTo(a.comment.createdAt),
    );
  }

  /// Called by Modular when the '/video' route scope is disposed.
  @override
  void dispose() {
    unawaited(_releaseCache());
    _playbackRevision++;
    _playbackSessions.close();
    _danmakuSessions.cancel();
    _commentSessions.cancel();
    _logSubscription?.cancel();
    _logSubscription = null;
    if (!_logStreamController.isClosed) {
      _logStreamController.close();
    }
    final videoSourceService = _videoSourceService;
    _videoSourceService = null;
    if (videoSourceService != null) {
      unawaited(videoSourceService.dispose());
    }
  }

  void enterFullScreen() {
    isFullscreen = true;
    DisplayModeService.enterFullScreen(lockOrientation: false);
  }

  void exitFullScreen() {
    isFullscreen = false;
    DisplayModeService.exitFullScreen();
  }

  void isDesktopFullscreen() async {
    if (isDesktop()) {
      isFullscreen = await windowManager.isFullScreen();
    }
  }

  void handleOnEnterFullScreen() async {
    isFullscreen = true;
  }

  void handleOnExitFullScreen() async {
    isFullscreen = false;
  }
}

class OfflineRoadListSnapshot {
  const OfflineRoadListSnapshot({
    required this.roads,
    required this.episodesByNumber,
    required this.displayRoadToOriginalRoad,
    required this.originalRoadToDisplayRoad,
  });

  final List<Road> roads;
  final Map<int, DownloadEpisode> episodesByNumber;
  final Map<int, int> displayRoadToOriginalRoad;
  final Map<int, int> originalRoadToDisplayRoad;
}

OfflineRoadListSnapshot buildOfflineRoadListSnapshot(
  List<DownloadEpisode> episodes,
) {
  final groupedEpisodes = <int, List<DownloadEpisode>>{};
  final episodesByNumber = <int, DownloadEpisode>{};

  for (final episode in episodes) {
    episodesByNumber[episode.taskNumber] = episode;
    groupedEpisodes.putIfAbsent(episode.road, () => []).add(episode);
  }

  final originalRoads = groupedEpisodes.keys.toList()..sort();
  final roads = <Road>[];
  final displayRoadToOriginalRoad = <int, int>{};
  final originalRoadToDisplayRoad = <int, int>{};

  for (final originalRoad in originalRoads) {
    final roadEpisodes = groupedEpisodes[originalRoad]!
      ..sort((a, b) => a.episodeNumber.compareTo(b.episodeNumber));
    final displayRoad = roads.length;
    displayRoadToOriginalRoad[displayRoad] = originalRoad;
    originalRoadToDisplayRoad[originalRoad] = displayRoad;
    roads.add(Road(
      name: originalRoad >= 0
          ? '播放列表${originalRoad + 1}'
          : '播放列表${displayRoad + 1}',
      data: roadEpisodes.map((e) => e.taskNumber.toString()).toList(),
      identifier: roadEpisodes
          .map((e) =>
              e.episodeName.isNotEmpty ? e.episodeName : '第${e.episodeNumber}集')
          .toList(),
    ));
  }

  return OfflineRoadListSnapshot(
    roads: roads,
    episodesByNumber: episodesByNumber,
    displayRoadToOriginalRoad: displayRoadToOriginalRoad,
    originalRoadToDisplayRoad: originalRoadToDisplayRoad,
  );
}

class EpisodeRef {
  const EpisodeRef({
    required this.listIndex,
    required this.roadIndex,
    required this.displayTitle,
    required this.pageUrl,
    required this.sortNumber,
    required this.historyEpisodeNumber,
    required this.danmakuEpisodeNumber,
    required this.originalRoadIndex,
    this.downloadTaskNumber,
  });

  final int listIndex;
  final int roadIndex;
  final String displayTitle;
  final String pageUrl;

  /// Episode sort number.
  /// - Online: parsed from [displayTitle] via [extractEpisodeNumber];
  ///   null when unparsable.
  /// - Offline: always the download record's episodeNumber.
  final int? sortNumber;
  final int historyEpisodeNumber;
  final int danmakuEpisodeNumber;
  final int originalRoadIndex;
  final int? downloadTaskNumber;

  factory EpisodeRef.online({
    required int listIndex,
    required int roadIndex,
    required String displayTitle,
    required String pageUrl,
  }) {
    final parsedEpisodeNumber = extractEpisodeNumber(displayTitle);
    return EpisodeRef(
      listIndex: listIndex,
      roadIndex: roadIndex,
      displayTitle: displayTitle,
      pageUrl: pageUrl,
      sortNumber: parsedEpisodeNumber > 0 ? parsedEpisodeNumber : null,
      historyEpisodeNumber: listIndex,
      danmakuEpisodeNumber:
          parsedEpisodeNumber > 0 ? parsedEpisodeNumber : listIndex,
      originalRoadIndex: roadIndex,
    );
  }

  const factory EpisodeRef.offline({
    required int listIndex,
    required int roadIndex,
    required String displayTitle,
    required String pageUrl,
    required int episodeNumber,
    int? downloadTaskNumber,
    required int originalRoadIndex,
  }) = _OfflineEpisodeRef;
}

class _OfflineEpisodeRef extends EpisodeRef {
  const _OfflineEpisodeRef({
    required super.listIndex,
    required super.roadIndex,
    required super.displayTitle,
    required super.pageUrl,
    required int episodeNumber,
    super.downloadTaskNumber,
    required super.originalRoadIndex,
  }) : super(
          sortNumber: episodeNumber,
          historyEpisodeNumber: episodeNumber,
          danmakuEpisodeNumber: episodeNumber,
        );
}
