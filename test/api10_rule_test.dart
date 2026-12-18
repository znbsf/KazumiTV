import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/plugins/plugins.dart';
import 'package:kazumi/services/plugin/rule_engine_models.dart';
import 'package:kazumi/services/plugin/xpath_rule_strategy.dart';
import 'package:kazumi/services/plugin/api_rule_strategy.dart';
import 'package:kazumi/services/plugin/plugin_import_parser.dart';
import 'package:kazumi/services/video_source/response_playlist.dart';
import 'package:kazumi/utils/episode_url.dart';

void main() {
  const base = 'https://media.example:8443/show/playlist?ep=1';
  test('API 10 playlist preserves remote keys, maps, variants and segments',
      () {
    final playlist = ResponsePlaylist.absolutize(
        '#EXTM3U\r\n#EXT-X-KEY:METHOD=AES-128,URI="../key?k=a%2Fb"\n'
        '#EXT-X-MAP:URI="//cdn.example/init.mp4"\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=42\n../sub/index.m3u8\n'
        '#EXTINF:4,\n./segment.ts?q=1\nhttps://other.example/2.ts\n',
        base);
    expect(
        playlist,
        '#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="https://media.example:8443/key?k=a%2Fb"\n'
        '#EXT-X-MAP:URI="https://cdn.example/init.mp4"\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=42\nhttps://media.example:8443/sub/index.m3u8\n'
        '#EXTINF:4,\nhttps://media.example:8443/show/segment.ts?q=1\nhttps://other.example/2.ts');
    expect(ResponsePlaylist.isTemporary(base), isFalse);
  });
  test('reject malformed and non-network manifests', () {
    for (final body in [
      'not a playlist',
      '#EXTM3U\nfile:///tmp/test',
      '#EXTM3U\n#EXT-X-KEY:URI="file:///a"',
      ('#EXTM3U\n').padRight(2097153, 'x')
    ]) {
      expect(
          () => ResponsePlaylist.absolutize(body, base), throwsFormatException);
    }
  });
  test('URLs preserve directory paths without invalidating prior episode keys',
      () {
    const src = 'https://site.example';
    expect(
        normalizeEpisodeUrl(src, '/watch/1/?ep=1#x/'), '$src/watch/1/?ep=1#x/');
    expect(normalizedEpisodeKey(src, '/watch/1/?ep=1#x/'),
        normalizedEpisodeKey(src, '/watch/1?ep=1#x/'));
    expect(normalizedEpisodeKey(src, '/watch/1/?ep=1'),
        isNot(normalizedEpisodeKey(src, '/watch/1?ep=2')));
  });
  test('API 10 imports and API 11 stays gated', () {
    for (final api in ['10', '11']) {
      final result = PluginImportParser.parse(jsonEncode({
        'api': api,
        'name': 'fixture',
        'baseURL': 'https://example.invalid',
        'searchURL': 'https://example.invalid/search?q=@keyword',
        'searchList': '//li',
        'searchName': '//a',
        'searchResult': '//a',
        'chapterRoads': '//ul',
        'chapterResult': '//a'
      }));
      expect(result.plugins.length, api == '10' ? 1 : 0);
    }
  });
  // Optional offline check against a checkout, never download rules in CI.
  final root = Platform.environment['KAZUMI_RULES_CHECKOUT'];
  if (root != null) {
    final catalog =
        jsonDecode(File('$root/index.json').readAsStringSync()) as List;
    for (final item in catalog) {
      final name = item['name'] as String;
      test('catalog import and round trip: $name', () {
        final parsed = PluginImportParser.parse(
            File('$root/$name.json').readAsStringSync());
        expect(parsed.failures, isEmpty);
        final plugin = Plugin.fromJson(parsed.plugins.single.toJson());
        expect(plugin.name, name);
        expect(plugin.version, item['version']);
        expect(plugin.requiresNewerClient, isFalse);
        const strategy = ApiRuleStrategy();
        if (plugin.usesApiSearch) {
          strategy.validateSearchConfig(plugin.searchApiConfig);
        }
        if (plugin.chapterMode == 'api') {
          strategy.validateChapterConfig(plugin.chapterApiConfig);
        }
        if (name == 'bnl' && plugin.version == '1.0') {
          final result = strategy.parseSearch(
              '{"data":{"list":[{"title_cn":"Example","id":42}]}}',
              plugin.searchApiConfig);
          final chapters = strategy.parseChapters(
              '{"data":[{"sort":"1","source_series_id":"xyz"}]}',
              plugin.chapterApiConfig,
              source: result.items.single.src,
              baseUrl: plugin.baseUrl);
          expect(
              Uri.parse(chapters.roads.single.data.single).path, '/watch/xyz');
        }
        if (name == 'xzh' && plugin.version == '1.0') {
          const xpath = XPathRuleStrategy();
          final config = RuleExecutionConfig(
              pluginName: name,
              baseUrl: plugin.baseUrl,
              usePost: plugin.usePost,
              searchMode: plugin.searchMode,
              chapterMode: plugin.chapterMode,
              searchUrl: plugin.searchURL,
              searchList: plugin.searchList,
              searchName: plugin.searchName,
              searchResult: plugin.searchResult,
              chapterRoads: plugin.chapterRoads,
              chapterResult: plugin.chapterResult,
              searchApiConfig: plugin.searchApiConfig,
              chapterApiConfig: plugin.chapterApiConfig,
              antiCrawlerConfig: plugin.antiCrawlerConfig);
          final search = xpath.parseSearch(
              '<div class="uk-animation-slide-bottom-small"><a href="/entry/"><h3>Example</h3></a></div>',
              config);
          expect(search.items.single.src, endsWith('/entry/'));
          final chapters = xpath.parseChapters(
              '<html><head><link rel="canonical" href="/play/1/"></head><body>'
              '<div class="episode-grid"><button>1</button><a href="/play/2/">2</a></div></body></html>',
              config);
          expect(chapters.roads.single.data.map((url) => Uri.parse(url).path),
              ['/play/1/', '/play/2/']);
        }
      });
    }
  }
}
