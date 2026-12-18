import 'dart:async';

import 'package:flutter/material.dart';
import 'package:kazumi/navigation.dart';
import 'package:kazumi/services/video_source/parser_fallback_memory.dart';
import 'package:kazumi/services/video_source/webview_video_source_service.dart';

/// Only foreground playback (including the source switch dialog) learns.
WebViewVideoSourceService playbackResolver() => WebViewVideoSourceService(
      fallbackMemory: const ParserFallbackMemory(),
      onParserNotice: showParserNotice,
    );

OverlayEntry? _notice;
Timer? _expiry;

/// Keep the notice above modal loading routes without moving remote focus.
void showParserNotice(String message) {
  final overlay = rootNavigatorKey.currentState?.overlay;
  if (overlay == null || !overlay.mounted) return;
  _expiry?.cancel();
  _removeNotice();
  _notice = OverlayEntry(
    builder: (context) => Positioned(
      top: 24,
      left: 24,
      right: 24,
      child: IgnorePointer(
        child: SafeArea(
          child: Center(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: const Color(0xE6202228),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
                child: Text(message,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      decoration: TextDecoration.none,
                    )),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  overlay.insert(_notice!);
  _expiry = Timer(const Duration(milliseconds: 2500), _removeNotice);
}

void _removeNotice() {
  _notice
    ?..remove()
    ..dispose();
  _notice = null;
}
