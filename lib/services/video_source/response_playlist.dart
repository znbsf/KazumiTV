import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:kazumi/utils/media.dart';
import 'package:path/path.dart' as path;

/// API 10. A non-GET HLS response cannot be fetched again by URL.
/// Materialize it only after the parser session has won the request.
class ResponsePlaylist {
  static const _folder = 'kazumi-response-hls';
  static final _fileName = RegExp(r'^[a-f0-9]{64}\.m3u8$');
  static final _attribute =
      RegExp(r'(\bURI\s*=\s*)"([^"]*)"', caseSensitive: false);

  static String absolutize(String body, String url) {
    final base = Uri.parse(url);
    if (!_network(base) || body.length > 2097152 || body.contains('\x00')) {
      throw const FormatException('Invalid HLS response');
    }
    final lines = const LineSplitter().convert(body.trim());
    if (lines.isEmpty || lines.first.trim() != '#EXTM3U') {
      throw const FormatException('Missing HLS header');
    }
    var expandedLength = body.length;
    String resolve(String reference) {
      if (reference.trim().isEmpty) {
        throw const FormatException('Empty HLS URI');
      }
      final uri = base.resolve(reference);
      if (!_network(uri)) throw const FormatException('Invalid HLS URI');
      final result = uri.toString();
      expandedLength += result.length - reference.length;
      if (expandedLength > 4194304) {
        throw const FormatException('Expanded HLS response too large');
      }
      return result;
    }

    return lines.map((line) {
      final text = line.trim();
      if (text.isEmpty) return '';
      if (!text.startsWith('#')) return resolve(text);
      if (!text.startsWith('#EXT')) return text;
      return text.replaceAllMapped(
          _attribute, (m) => '${m[1]}"${resolve(m[2]!)}"');
    }).join('\n');
  }

  static bool _network(Uri uri) =>
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty;

  static bool isTemporary(String url) =>
      path.isAbsolute(url) &&
      path.basename(path.dirname(url)) == _folder &&
      _fileName.hasMatch(path.basename(url));

  // The native player may reopen the manifest on retries. Age out only
  // files owned by this store, never unrelated player or download caches.
  static DateTime? _lastSweep;
  static Future<void> _sweep(Directory folder) async {
    final now = DateTime.now();
    if (_lastSweep != null &&
        now.difference(_lastSweep!) < const Duration(hours: 1)) {
      return;
    }
    _lastSweep = now;
    try {
      await for (final entry in folder.list(followLinks: false)) {
        if (entry is! File || !isTemporary(entry.path)) continue;
        if (now.difference(await entry.lastModified()) >
            const Duration(days: 1)) {
          await entry.delete();
        }
      }
    } on FileSystemException {
      // Android may reclaim files independently.
    }
  }

  static Future<String> save(String body, String url) async {
    final content = utf8.encode(absolutize(body, url));
    final folder =
        await Directory(path.join(await getPlayerTempPath(), _folder))
            .create(recursive: true);
    final file =
        File(path.join(folder.path, '${sha256.convert(content)}.m3u8'));
    final pending =
        File('${file.path}.${DateTime.now().microsecondsSinceEpoch}.part');
    try {
      await pending.writeAsBytes(content, flush: true);
      await pending.rename(file.path);
    } finally {
      if (await pending.exists()) await pending.delete();
    }
    unawaited(_sweep(folder));
    return file.path;
  }

  static Future<String> read(String url) async {
    final expected =
        path.join(await getPlayerTempPath(), _folder, path.basename(url));
    if (!isTemporary(url) || expected != url) {
      throw const FormatException('Unknown HLS file');
    }
    return File(expected).readAsString();
  }
}
