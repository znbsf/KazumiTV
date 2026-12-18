import 'dart:convert';

import 'package:kazumi/services/storage/storage.dart';

/// A successful fallback temporarily inverts the user's choice for this host.
/// Never store episode URLs, query strings, or the nested player's address.
class ParserFallbackMemory {
  const ParserFallbackMemory({
    this.read = _read,
    this.write = _write,
    this.now = DateTime.now,
  });

  final String Function() read;
  final Future<void> Function(String) write;
  final DateTime Function() now;
  static const lifetime = Duration(hours: 24);
  static const capacity = 64;

  static String _read() => GStorage.getSetting(SettingsKeys.parserFallbacks);
  static Future<void> _write(String value) =>
      GStorage.putSetting(SettingsKeys.parserFallbacks, value);

  String? _host(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.host.isEmpty ||
        !(uri.isScheme('https') || uri.isScheme('http'))) {
      return null;
    }
    return uri.host;
  }

  Map<String, int> _active(int time) {
    final result = <String, int>{};
    try {
      final raw = read();
      if (raw.isEmpty) return result;
      final data = jsonDecode(raw);
      if (data is Map<String, dynamic>) {
        for (final entry in data.entries) {
          final stamp = entry.value;
          if (stamp is int &&
              stamp <= time &&
              stamp > time - lifetime.inMilliseconds) {
            result[entry.key] = stamp;
          }
        }
      }
    } on FormatException {
      // Replace malformed data on the next successful retry.
    }
    return result;
  }

  bool prefersBackup(String url) {
    final host = _host(url);
    return host != null &&
        _active(now().millisecondsSinceEpoch).containsKey(host);
  }

  Future<void> record(String url, {required bool useBackup}) async {
    final host = _host(url);
    if (host == null) return;
    final time = now().millisecondsSinceEpoch;
    final entries = _active(time)..remove(host);
    if (useBackup) entries[host] = time;
    while (entries.length > capacity) {
      entries.remove(entries.keys.first);
    }
    await write(jsonEncode(entries));
  }
}
