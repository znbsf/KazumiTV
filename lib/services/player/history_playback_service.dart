import 'package:kazumi/utils/episode_url.dart';
import 'package:kazumi/modules/download/download_module.dart';
import 'package:kazumi/modules/history/history_module.dart';
import 'package:kazumi/pages/download/download_controller.dart';
import 'package:kazumi/pages/video/video_playback_args.dart';
import 'package:kazumi/plugins/plugins.dart';
import 'package:kazumi/plugins/plugins_controller.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:kazumi/services/player/recent_video_cache_service.dart';
import 'package:kazumi/services/player/recent_video_playback.dart';
import 'package:kazumi/services/plugin/rule_engine_models.dart'
    show RuleCancelToken;

sealed class HistoryPlaybackResult {
  const HistoryPlaybackResult();
}

class HistoryPlaybackReady extends HistoryPlaybackResult {
  const HistoryPlaybackReady(this.args);

  final VideoPlaybackArgs args;
}

class HistoryPlaybackUnavailable extends HistoryPlaybackResult {
  const HistoryPlaybackUnavailable(this.reason);

  final String reason;
}

/// Restores a history entry into arguments the player route can take.
///
/// The history page and the my page share this one resolution path; cards
/// carry no source-lookup logic of their own.
class HistoryPlaybackService {
  HistoryPlaybackService(this._pluginsController, this._downloadController,
      {RecentVideoCacheService? recentCache})
      : _recentCache = recentCache ?? RecentVideoCacheService.shared;

  final RecentVideoCacheService _recentCache;

  final PluginsController _pluginsController;
  final DownloadController _downloadController;

  /// [cancelToken] lets the caller abort the online lookup, e.g. when the
  /// loading dialog it put up is dismissed.
  Future<HistoryPlaybackResult> open(
    History history, {
    RuleCancelToken? cancelToken,
  }) async {
    if (HistoryEntryKind.normalize(history.entryKind) ==
        HistoryEntryKind.offline) {
      final args = _offlineArgs(history);
      return args == null
          ? const HistoryPlaybackUnavailable('未找到可用缓存')
          : HistoryPlaybackReady(args);
    }

    if (cancelToken?.isCancelled == true) {
      return const HistoryPlaybackUnavailable('已取消');
    }
    final args = await _onlineArgs(history, cancelToken);
    if (cancelToken?.isCancelled == true) {
      return const HistoryPlaybackUnavailable('已取消');
    }
    if (args != null) return HistoryPlaybackReady(args);
    // Keep normal online playback (including next episode) when possible.
    // An unavailable source may still have this exact episode on disk.
    if (history.episodePageUrl.isNotEmpty) {
      final cache = _recentCache;
      final plugin = _pluginsController.enabledPlugins
          .where((p) => p.name == history.adapterName)
          .firstOrNull;
      if (plugin != null && cache.enabled) {
        try {
          final entries =
              await cache.list().timeout(const Duration(seconds: 2));
          if (cancelToken?.isCancelled != true &&
              cache.enabled &&
              _pluginsController.enabledPlugins.contains(plugin)) {
            for (final entry in entries) {
              if (matchesRecentEpisode(entry, history, plugin.baseUrl)) {
                return HistoryPlaybackReady(
                    recentVideoPlayback(entry, subject: history.bangumiItem));
              }
            }
          }
        } catch (error) {
          KazumiLogger()
              .w('History: offline fallback unavailable', error: error);
        }
      }
    }
    return const HistoryPlaybackUnavailable('在线源不可用，请重新选择播放源');
  }

  Future<VideoPlaybackArgs?> _onlineArgs(
    History history,
    RuleCancelToken? cancelToken,
  ) async {
    if (history.lastSrc.isEmpty) {
      return null;
    }
    Plugin? targetPlugin;
    for (final plugin in _pluginsController.enabledPlugins) {
      if (plugin.name == history.adapterName) {
        targetPlugin = plugin;
        break;
      }
    }
    if (targetPlugin == null) {
      return null;
    }
    try {
      final roads = await targetPlugin.queryChapterRoads(
        history.lastSrc,
        cancelToken: cancelToken,
      );
      if (roads.isEmpty) {
        return null;
      }
      return OnlineVideoPlaybackArgs(
        bangumiItem: history.bangumiItem,
        plugin: targetPlugin,
        title: history.bangumiItem.nameCn.isEmpty
            ? history.bangumiItem.name
            : history.bangumiItem.nameCn,
        src: history.lastSrc,
        roads: roads,
      );
    } catch (_) {
      KazumiLogger().w("QueryManager: failed to query roads");
      return null;
    }
  }

  VideoPlaybackArgs? _offlineArgs(History history) {
    final downloadedEpisodes = _downloadController.getCompletedEpisodes(
      history.bangumiItem.id,
      history.adapterName,
    );
    if (downloadedEpisodes.isEmpty) {
      return null;
    }

    // The page url pins the exact episode; the number is the legacy fallback.
    DownloadEpisode? targetEpisode;
    DownloadEpisode? numberMatch;
    for (final episode in downloadedEpisodes) {
      if (history.episodePageUrl.isNotEmpty &&
          episodeUrlKey(episode.episodePageUrl) ==
              episodeUrlKey(history.episodePageUrl)) {
        targetEpisode = episode;
        break;
      }
      if (episode.episodeNumber == history.lastWatchEpisode) {
        numberMatch ??= episode;
      }
    }
    if (history.episodePageUrl.isEmpty) targetEpisode ??= numberMatch;
    if (targetEpisode == null) {
      return null;
    }

    final localPath = _downloadController.getLocalVideoPath(
      history.bangumiItem.id,
      history.adapterName,
      targetEpisode.taskNumber,
    );
    if (localPath == null) {
      return null;
    }

    return OfflineVideoPlaybackArgs(
      bangumiItem: history.bangumiItem,
      pluginName: history.adapterName,
      episodeNumber: targetEpisode.taskNumber,
      road: targetEpisode.road,
      downloadedEpisodes: downloadedEpisodes,
    );
  }
}
