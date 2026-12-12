import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/modules/history/history_module.dart';
import 'package:kazumi/pages/init_page.dart';
import 'package:kazumi/services/platform/tv_mode.dart';
import 'package:kazumi/services/player/recent_video_cache.dart';
import 'package:kazumi/services/player/recent_video_playback.dart';
import 'support/tv_focus_fixtures.dart';

void main() {
  testWidgets(
      'slow TV startup remains visible with an exit and a focused retry',
      (tester) async {
    TvMode.setEnabledForTesting(true);
    addTearDown(() => TvMode.setEnabledForTesting(false));
    await tester
        .pumpWidget(const MaterialApp(home: StartupView(message: '打开中')));
    expect(find.text('KazumiTV'), findsOneWidget);
    expect(find.text('退出'), findsNothing);
    await tester.pump(const Duration(seconds: 11));
    expect(find.text('退出'), findsOneWidget);
    var retried = false;
    await tester.pumpWidget(MaterialApp(
        home: StartupView(message: '失败', onRetry: () => retried = true)));
    await tester.pumpAndSettle();
    expect(find.text('退出'), findsNothing);
    await tester.tap(find.text('重试'));
    expect(retried, isTrue);
  });

  test('only the same complete cached episode is eligible for offline fallback',
      () {
    final history = History(
        focusItem(12), 4, 'source', DateTime(2026), '/show', '第四集',
        episodePageUrl: '/a/4')
      ..progresses[4] = Progress(4, 1, 42000);
    const base = 'https://example.invalid';
    final id = RecentVideoCache.keyFor(
        jsonEncode([12, 'source', base, 1, '$base/a/4', true]));
    final entry = <String, dynamic>{
      'id': id,
      'complete': true,
      'total': 1,
      'saved': 1,
      'bytes': 100,
      'metadata': {
        'bangumiId': 12,
        'episode': 4,
        'episodeTitle': '第四集',
        'pluginName': 'source',
        'road': 1,
        'title': 'sample',
        'adBlocker': true
      }
    };
    expect(matchesRecentEpisode(entry, history, base), isTrue);
    final args = recentVideoPlayback(entry, subject: history.bangumiItem);
    expect(args.recentCacheId, id);
    expect(args.bangumiItem, same(history.bangumiItem));
    expect(args.episodeNumber, 4);
    expect(matchesRecentEpisode({...entry, 'complete': false}, history, base),
        isFalse);
    expect(
        matchesRecentEpisode(entry, history, 'https://other.invalid'), isFalse);
    history.episodePageUrl = '/b/4';
    expect(matchesRecentEpisode(entry, history, base), isFalse);
  });
}
