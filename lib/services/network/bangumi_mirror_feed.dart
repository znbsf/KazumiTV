import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:kazumi/request/config/bangumi_mirror_config.dart';
import 'package:kazumi/request/core/dio_factory.dart';
import 'package:kazumi/request/core/network_config.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:path_provider/path_provider.dart';

class BangumiMirrorFeed {
  BangumiMirrorFeed({
    Future<Directory> Function()? directory,
    Future<String> Function()? download,
    DateTime Function()? now,
  })  : _directory = directory ?? getApplicationSupportDirectory,
        _download = download ?? _fetch,
        _now = now ?? DateTime.now;

  static final instance = BangumiMirrorFeed();
  static const url =
      'https://raw.githubusercontent.com/znbsf/KazumiTV/main/config/bangumi-mirrors.json';
  static const _timeout = Duration(seconds: 5);
  static const _refreshInterval = Duration(hours: 6);
  static const _retryInterval = Duration(minutes: 5);

  final Future<Directory> Function() _directory;
  final Future<String> Function() _download;
  final DateTime Function() _now;
  BangumiMirrorConfig _current = BangumiMirrorConfig.defaults;
  BangumiMirrorConfig get current => _current;
  Future<void>? _inFlight;
  DateTime? _nextRefresh;
  bool _restored = false;

  Future<void> refresh() {
    final currentRefresh = _inFlight;
    if (currentRefresh != null) return currentRefresh;
    final nextRefresh = _nextRefresh;
    if (nextRefresh != null && _now().isBefore(nextRefresh)) {
      return Future.value();
    }
    return _inFlight = _refresh().whenComplete(() => _inFlight = null);
  }

  Future<void> _refresh() async {
    File? cache;
    try {
      final directory = await _directory();
      cache = File('${directory.path}/bangumi-mirrors.json');
      if (!_restored && await cache.exists()) {
        if (await cache.length() > BangumiMirrorConfig.maxBytes) {
          throw const FormatException('Oversized Bangumi mirror cache');
        }
        _current = BangumiMirrorConfig.parse(await cache.readAsString());
      }
    } catch (_) {
      // A missing or invalid cache can be replaced by the next valid feed.
    }
    _restored = true;

    try {
      final contents = await _download();
      final config = BangumiMirrorConfig.parse(contents);
      _current = config;
      _nextRefresh = _now().add(_refreshInterval);
      KazumiLogger()
          .i('Bangumi mirror feed loaded: ${Uri.parse(config.v0).host}');
      if (cache != null) {
        final temporary = File('${cache.path}.tmp');
        try {
          await temporary.writeAsString(contents, flush: true);
          await temporary.rename(cache.path);
        } catch (_) {
          // The current session can still use the validated configuration.
        }
      }
    } catch (_) {
      _nextRefresh = _now().add(_retryInterval);
      KazumiLogger().w(
          'Bangumi mirror feed unavailable; using saved or built-in endpoints');
    }
  }

  static Future<String> _fetch() async {
    final dio = DioFactory.createForConfig(NetworkConfig.fromSettings(
      connectTimeout: _timeout,
      receiveTimeout: _timeout,
    ).copyWith(enableLog: false));
    try {
      return await _read(dio).timeout(_timeout);
    } finally {
      dio.close(force: true);
    }
  }

  static Future<String> _read(Dio dio) async {
    final response = await dio.get<ResponseBody>(
      url,
      options:
          Options(responseType: ResponseType.stream, followRedirects: false),
    );
    final bytes = <int>[];
    await for (final chunk in response.data!.stream) {
      if (bytes.length + chunk.length > BangumiMirrorConfig.maxBytes) {
        throw const FormatException('Bangumi mirror feed is too large');
      }
      bytes.addAll(chunk);
    }
    return utf8.decode(bytes);
  }
}
