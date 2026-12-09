import 'dart:convert';

import 'package:kazumi/request/config/api_endpoints.dart';

class BangumiMirrorConfig {
  const BangumiMirrorConfig._(this.v0, this.secondarySearch, this.p1);

  static const defaults = BangumiMirrorConfig._(
    ApiEndpoints.bangumiSearchMirrorDomain,
    ApiEndpoints.bangumiSearchFallbackMirrorDomain,
    ApiEndpoints.bangumiNextMirrorDomain,
  );

  static const maxBytes = 4096;
  final String v0;
  final String? secondarySearch;
  final String p1;

  factory BangumiMirrorConfig.parse(String contents) {
    if (utf8.encode(contents).length > maxBytes) {
      throw const FormatException('Bangumi mirror configuration is too large');
    }
    final data = jsonDecode(contents);
    if (data is! Map ||
        data['version'] is! int ||
        data['version'] != 1 ||
        data.keys.any((key) =>
            !const {'version', 'v0', 'secondarySearch', 'p1'}.contains(key))) {
      throw const FormatException('Unsupported Bangumi mirror configuration');
    }
    final v0 = _origin(data['v0']);
    final secondary = data['secondarySearch'] == null
        ? null
        : _origin(data['secondarySearch']);
    if (secondary == v0) {
      throw const FormatException('Duplicate Bangumi search mirror');
    }
    return BangumiMirrorConfig._(v0, secondary, _origin(data['p1']));
  }

  static final _hostName = RegExp(
    r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$',
  );

  static String _origin(Object? raw) {
    final uri = raw is String ? Uri.tryParse(raw) : null;
    if (uri == null ||
        uri.scheme != 'https' ||
        raw != 'https://${uri.host}' ||
        uri.host.length > 253 ||
        !_hostName.hasMatch(uri.host) ||
        uri.host.endsWith('.local') ||
        const {
          ApiEndpoints.bangumiAPIDomain,
          ApiEndpoints.bangumiAPINextDomain,
          ApiEndpoints.bangumiMirrorDomain,
          ApiEndpoints.bangumiAuthAPIMirrorDomain,
        }.contains(raw)) {
      throw const FormatException('Invalid public Bangumi mirror origin');
    }
    return raw as String;
  }
}
