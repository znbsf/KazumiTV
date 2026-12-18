// Debug-only emulator test. The test server is bound to localhost via adb reverse.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:kazumi/pages/settings/player_settings.dart';
import 'package:kazumi/navigation.dart';
import 'package:kazumi/pages/video/parser_notice.dart';
import 'package:kazumi/services/video_source/parser_fallback_memory.dart';
import 'package:kazumi/services/platform/tv_mode.dart';
import 'package:kazumi/services/player/media_runtime.dart';
import 'package:kazumi/services/player/player_error_mapper.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/video_source/video_source_service.dart';
import 'package:kazumi/services/video_source/webview_video_source_service.dart';
import 'package:kazumi/utils/http_headers.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
// ignore: depend_on_referenced_packages
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

const _server = 'http://127.0.0.1:18657';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!kDebugMode ||
      (await PackageInfo.fromPlatform()).packageName !=
          'com.znbsf.kazumi.fluttertv.remoteqa') {
    throw StateError('Requires remoteqa debug');
  }
  await TvMode.initialize();
  final support = await getApplicationSupportDirectory();
  await Hive.initFlutter('${support.path}/gecko_qa');
  await GStorage.init();
  runApp(MaterialApp(
      navigatorKey: rootNavigatorKey,
      theme: ThemeData.dark(),
      home: const _Probe()));
}

class _Probe extends StatefulWidget {
  const _Probe();
  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> {
  VideoController? video;
  String status = 'Starting';
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_run()));
  }

  void mark(String text) {
    debugPrint('GECKO_QA $text');
    if (mounted) setState(() => status = text);
  }

  Future<void> _run() async {
    final http = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      final response =
          await (await http.getUrl(Uri.parse('$_server/cases'))).close();
      final cases =
          jsonDecode(await utf8.decoder.bind(response).join()) as List;
      for (final c in cases) {
        final String name = c['name'];
        if (name == 'settings') {
          mark(
              'settings preferGecko=${GStorage.getSetting(SettingsKeys.preferGecko)}');
          if (mounted) {
            await Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => const PlayerSettingsPage()));
          }
          mark(
              'returned preferGecko=${GStorage.getSetting(SettingsKeys.preferGecko)}');
          continue;
        }
        if (c['resetMemory'] == true) {
          await GStorage.putSetting(SettingsKeys.parserFallbacks, '');
        }
        if (c.containsKey('geckoFirst')) {
          await GStorage.putSetting(
              SettingsKeys.preferGecko, c['geckoFirst'] == true);
        }
        final traces = <String>[];
        final service = WebViewVideoSourceService(
          fallbackMemory: const ParserFallbackMemory(),
          onParserNotice: (message) {
            debugPrint('GECKO_QA $name notice=$message');
            showParserNotice(message);
          },
          diagnosticSink: traces.add,
        );
        final clock = Stopwatch()..start();
        mark('$name begin');
        try {
          final source = await service.resolve(
            c['url'],
            useLegacyParser: false,
            offset: 3,
            timeout: Duration(seconds: c['seconds'] ?? 15),
          );
          final usedGecko = traces.any((s) => s.contains('geckoview'));
          final uri = Uri.parse(source.url);
          mark(
              '$name host=${uri.host} hls=${uri.path.endsWith(".m3u8")} local=${uri.host.isEmpty}');
          final attempts = traces
              .expand((s) => jsonDecode(s)['events'] as List)
              .where((e) => e['stage'] == 'initialize')
              .map((e) => e['detail'].split(' ').first.split('=').last)
              .join(',');
          mark('$name order=$attempts');
          if ((c['order'] != null && attempts != c['order']) ||
              source.offset != 3) {
            throw StateError('wrong parser or offset');
          }
          if (c['manifest'] == true &&
              source.url != '$_server/master.m3u8?quality=1') {
            throw StateError('incorrect GET playlist URL');
          }
          if (c['playlist'] == true) {
            final text = await File(source.url).readAsString();
            if (!text.contains('$_server/segment.ts')) {
              throw StateError('incorrect playlist');
            }
          }
          mark(
              '$name resolved gecko=$usedGecko ms=${clock.elapsedMilliseconds}');
          if (c['play'] == true) await _play(name, source);
          mark('$name PASS');
        } catch (e) {
          if (e is VideoSourceRejectedException) mark('$name ${e.message}');
          mark(
              '$name ${e.runtimeType} ms=${clock.elapsedMilliseconds} gecko=${traces.any((s) => s.contains('geckoview'))}');
        } finally {
          for (final trace in traces) {
            for (final event in jsonDecode(trace)['events']) {
              if (const {
                'gecko_page',
                'retry',
                'same_episode',
                'fallback',
                'hls_rejected'
              }.contains(event['stage'])) {
                debugPrint(
                    'GECKO_QA $name ${event["stage"]} ${event["resource"]} ${event["detail"]}');
              }
            }
          }
          await service.dispose();
        }
      }
      mark('Finished');
    } finally {
      http.close(force: true);
    }
  }

  Future<void> _play(String name, VideoSource source) async {
    final player = createMediaPlayer(
        configuration:
            const PlayerConfiguration(osc: false, logLevel: MPVLogLevel.warn));
    final hint = PlaybackHttpHint();
    final logs = player.stream.log.listen((event) {
      if (['warn', 'error', 'fatal'].contains(event.level)) {
        hint.observe(event.text);
      }
    });
    final errors = player.stream.error.listen((error) {
      debugPrint('GECKO_QA $name playerError ${hint.take() ?? "unknown"}');
    });
    try {
      final view = VideoController(player,
          configuration: const VideoControllerConfiguration(
              vo: 'gpu',
              hwdec: 'no',
              enableHardwareAcceleration: false,
              enableAndroidSurfaceProducer: false));
      setState(() => video = view);
      await WidgetsBinding.instance.endOfFrame;
      await player.setVolume(0);
      await player
          .open(Media(source.url, httpHeaders: {
            'user-agent': getRandomUA(),
          }))
          .timeout(const Duration(seconds: 10));
      await view.waitUntilFirstFrameRendered
          .timeout(const Duration(seconds: 12));
      final first = player.state.position;
      mark(
          '$name firstFrame ${player.state.width}x${player.state.height} at=${first.inMilliseconds}');
      await Future<void>.delayed(const Duration(seconds: 6));
      final end = player.state.position;
      mark('$name position=${end.inMilliseconds}');
      if (end - first < const Duration(seconds: 1)) {
        throw StateError('no progress');
      }
    } finally {
      if (mounted) setState(() => video = null);
      await errors.cancel();
      await logs.cancel();
      await player.dispose();
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Stack(children: [
          if (video != null)
            Positioned.fill(
                child: Video(controller: video!, controls: NoVideoControls)),
          Align(
              alignment: Alignment.bottomCenter,
              child: ColoredBox(color: Colors.black, child: Text(status))),
        ]),
      );
}
