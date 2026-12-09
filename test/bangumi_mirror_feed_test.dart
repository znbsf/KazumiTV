import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/request/clients/bangumi_public_route.dart';
import 'package:kazumi/request/config/bangumi_mirror_config.dart';
import 'package:kazumi/services/network/bangumi_mirror_feed.dart';

const _feed = '''
{
  "version": 1,
  "v0": "https://api.example.com",
  "secondarySearch": "https://search.example.com",
  "p1": "https://next.example.com"
}
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('published endpoints preserve the official path and pagination', () {
    final config = BangumiMirrorConfig.parse(_feed);
    final search = BangumiPublicRoute.match(
      'https://api.bgm.tv/v0/search/subjects?limit=20&offset=40',
      'POST',
      mirrors: config,
    )!;
    expect(search.mirror.toString(),
        'https://api.example.com/v0/search/subjects?limit=20&offset=40');
    expect(search.secondarySearchMirror?.toString(),
        'https://search.example.com/v0/search/subjects?limit=20&offset=40');
    final comments = BangumiPublicRoute.match(
      'https://next.bgm.tv/p1/subjects/485/comments',
      'GET',
      mirrors: config,
    )!;
    expect(comments.mirror.host, 'next.example.com');
    expect(comments.secondarySearchMirror, isNull);
    expect(
      BangumiPublicRoute.match('https://api.bgm.tv/v0/me', 'GET',
          mirrors: config),
      isNull,
    );
  });

  test('invalid schema, URLs or duplicate search mirrors are rejected', () {
    for (final raw in [
      _feed.replaceFirst('"version": 1', '"version": 2'),
      _feed.replaceFirst('"version": 1', '"version": 1.0'),
      _feed.replaceFirst('https://api.example.com', 'http://api.example.com'),
      _feed.replaceFirst(
          'https://api.example.com', 'https://api.example.com/x'),
      _feed.replaceFirst(
          'https://api.example.com', 'https://u@api.example.com'),
      _feed.replaceFirst(
          'https://api.example.com', 'https://api.example.com:443'),
      _feed.replaceFirst('https://api.example.com', 'https://api.bgmapi.com'),
      _feed.replaceFirst('https://api.example.com', 'https://127.0.0.1'),
      _feed.replaceFirst(
          'https://search.example.com', 'https://api.example.com'),
      _feed.padRight(4097),
    ]) {
      expect(() => BangumiMirrorConfig.parse(raw), throwsFormatException,
          reason: raw.substring(0, 50));
    }
  });

  late Directory directory;
  group('background refresh', () {
    setUp(() async {
      directory = await Directory.systemTemp.createTemp('kazumi_mirror_feed_');
      addTearDown(() => directory.delete(recursive: true));
    });

    test('built-ins are available while one shared download is pending',
        () async {
      final pending = Completer<String>();
      var calls = 0;
      final feed = BangumiMirrorFeed(
        directory: () async => directory,
        download: () {
          calls++;
          return pending.future;
        },
      );
      final refresh = feed.refresh();
      expect(identical(refresh, feed.refresh()), isTrue);
      expect(feed.current.v0, BangumiMirrorConfig.defaults.v0);
      pending.complete(_feed);
      await refresh;
      expect(feed.current.v0, 'https://api.example.com');
      await feed.refresh();
      expect(calls, 1);
    });

    test('offline restart and invalid downloads retain a valid saved list',
        () async {
      Future<Directory> location() async => directory;
      final first =
          BangumiMirrorFeed(directory: location, download: () async => _feed);
      await first.refresh();
      final restarted = BangumiMirrorFeed(
        directory: location,
        download: () async => throw const SocketException('offline'),
      );
      await restarted.refresh();
      expect(restarted.current.v0, 'https://api.example.com');
      final invalid = BangumiMirrorFeed(
        directory: location,
        download: () async => '{"version":999}',
      );
      await invalid.refresh();
      expect(invalid.current.v0, 'https://api.example.com');
      expect(
          await File('${directory.path}/bangumi-mirrors.json').readAsString(),
          _feed);
    });

    test(
        'corrupt cache falls back to built-ins and a valid feed can replace it',
        () async {
      var now = DateTime(2026, 12, 1);
      var calls = 0;
      final cached = File('${directory.path}/bangumi-mirrors.json');
      await cached.writeAsString('bad cache');
      final feed = BangumiMirrorFeed(
        directory: () async => directory,
        now: () => now,
        download: () async {
          if (++calls == 1) throw const SocketException('offline');
          return _feed;
        },
      );
      await feed.refresh();
      expect(feed.current.v0, BangumiMirrorConfig.defaults.v0);
      await feed.refresh();
      expect(calls, 1);
      now = now.add(const Duration(minutes: 5));
      await feed.refresh();
      expect(feed.current.v0, 'https://api.example.com');
      expect(await cached.readAsString(), _feed);
    });
  });
}
