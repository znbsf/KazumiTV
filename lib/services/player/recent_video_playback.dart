import 'dart:convert';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/download/download_module.dart';
import 'package:kazumi/modules/history/history_module.dart';
import 'package:kazumi/pages/video/video_playback_args.dart';
import 'package:kazumi/services/player/recent_video_cache.dart';
import 'package:kazumi/utils/episode_url.dart';

/// Match the exact page, even when two seasons share the same episode number.
/// Never persist the original page URL in a cache manifest.
bool matchesRecentEpisode(
    Map<String, dynamic> entry, History history, String baseUrl) {
  final meta = entry['metadata'];
  if (entry['complete'] != true ||
      meta is! Map ||
      meta['bangumiId'] != history.bangumiItem.id ||
      meta['pluginName'] != history.adapterName ||
      meta['episode'] != history.lastWatchEpisode ||
      history.episodePageUrl.isEmpty) {
    return false;
  }
  final road = history.progresses[history.lastWatchEpisode]?.road;
  if (road == null || road != meta['road']) return false;
  final page = normalizedEpisodeKey(baseUrl, history.episodePageUrl);
  return entry['id'] ==
      RecentVideoCache.keyFor(jsonEncode([
        history.bangumiItem.id,
        history.adapterName,
        baseUrl,
        road,
        page,
        meta['adBlocker'] == true,
      ]));
}

OfflineVideoPlaybackArgs recentVideoPlayback(Map<String, dynamic> entry,
    {BangumiItem? subject}) {
  final meta = Map<String, dynamic>.from(entry['metadata'] as Map);
  final title = meta['title'] as String;
  final number = meta['episode'] as int;
  final road = meta['road'] as int;
  final bangumi = subject ??
      BangumiItem(
          id: meta['bangumiId'] as int,
          type: 2,
          name: title,
          nameCn: title,
          summary: '',
          airDate: '',
          airWeekday: 0,
          rank: 0,
          images: {},
          tags: [],
          alias: [],
          ratingScore: 0,
          votes: 0,
          votesCount: [],
          info: '');
  return OfflineVideoPlaybackArgs(
    bangumiItem: bangumi,
    pluginName: meta['pluginName'] as String,
    episodeNumber: number,
    road: road,
    recentCacheId: entry['id'] as String,
    downloadedEpisodes: [
      DownloadEpisode(
          number,
          meta['episodeTitle'] as String,
          road,
          DownloadStatus.completed,
          100,
          entry['total'] as int,
          entry['saved'] as int,
          '',
          '',
          '',
          null,
          '',
          entry['bytes'] as int,
          '')
    ],
  );
}
