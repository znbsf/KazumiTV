import 'dart:async';
import 'package:kazumi/services/platform/app_remote.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:kazumi/bean/widget/tv_artwork.dart';
import 'package:kazumi/bean/widget/tv_desktop_navigation.dart';
import 'package:kazumi/bean/widget/tv_focusable_surface.dart';
import 'package:kazumi/modules/history/history_module.dart';
import 'package:kazumi/repositories/history_repository.dart';

/// Release OK to resume, or hold it for details.
class TvRecentWatch extends StatefulWidget {
  const TvRecentWatch({
    super.key,
    required this.entries,
    required this.onOpen,
    required this.onNavigation,
  });
  final Future<void> Function(History, FocusNode, bool) onOpen;
  final VoidCallback onNavigation;
  final List<History> entries;
  @override
  State<TvRecentWatch> createState() => _TvRecentWatchState();
  static List<History> items({IHistoryRepository? repository}) {
    return (repository ?? HistoryRepository()).recentSubjects();
  }
}

class _TvRecentWatchState extends State<TvRecentWatch> {
  final _nodes = <int, FocusNode>{};
  final _returnUses = <FocusNode, int>{};
  Set<int> _visibleIds = {};
  bool _pruneScheduled = false;
  Timer? _hold;
  FocusNode? _pressed;

  void _resetPress() {
    _hold?.cancel();
    _pressed = null;
  }

  KeyEventResult _key(History entry, FocusNode node, KeyEvent event) {
    final key = event.logicalKey;
    if (key != LogicalKeyboardKey.select &&
        key != LogicalKeyboardKey.enter &&
        key != LogicalKeyboardKey.numpadEnter &&
        key != LogicalKeyboardKey.gameButtonA) {
      return _handleNavigation(node, event);
    }
    if (event is KeyDownEvent) {
      _resetPress();
      if (event is RemoteTapEvent) {
        // Phone taps have no separate key-up event.
        unawaited(_open(entry, node));
      } else if (!event.synthesized) {
        _pressed = node;
        _hold = Timer(const Duration(milliseconds: 550), () {
          _resetPress();
          if (mounted &&
              _visibleIds.contains(entry.bangumiItem.id) &&
              node.hasPrimaryFocus) {
            unawaited(_open(entry, node, details: true));
          }
        });
      }
    } else if (event is KeyUpEvent && _pressed == node) {
      _resetPress();
      if (!event.synthesized) unawaited(_open(entry, node));
    }
    return KeyEventResult.handled;
  }

  @override
  void dispose() {
    _resetPress();
    for (final n in _nodes.values) {
      n.dispose();
    }
    _returnUses.clear();
    super.dispose();
  }

  Future<void> _open(History entry, FocusNode node,
      {bool details = false}) async {
    tvArtworkController.select(entry.bangumiItem);
    // The home owns route/focus generations for both posters and recent links.
    // Keep the origin alive until that owner has finished its return request.
    _returnUses.update(node, (count) => count + 1, ifAbsent: () => 1);
    try {
      final playable = entry.lastSrc.isNotEmpty ||
          entry.entryKind == HistoryEntryKind.offline;
      await widget.onOpen(entry, node, playable && !details);
    } finally {
      final uses = _returnUses[node] ?? 0;
      if (uses <= 1) {
        _returnUses.remove(node);
      } else {
        _returnUses[node] = uses - 1;
      }
      if (mounted) _schedulePrune();
    }
  }

  void _schedulePrune() {
    if (_pruneScheduled) return;
    _pruneScheduled = true;
    // Focus children detach during the rebuild; dispose their external nodes
    // only after that frame, and retain nodes used by a pending route return.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pruneScheduled = false;
      if (!mounted) return;
      final obsolete = _nodes.entries
          .where((entry) =>
              !_visibleIds.contains(entry.key) &&
              !_returnUses.containsKey(entry.value))
          .toList();
      for (final entry in obsolete) {
        _nodes.remove(entry.key);
        entry.value.dispose();
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  KeyEventResult _handleNavigation(FocusNode node, KeyEvent event) {
    if ((event is KeyDownEvent || event is KeyRepeatEvent) &&
        (event.logicalKey == LogicalKeyboardKey.arrowLeft ||
            event.logicalKey == LogicalKeyboardKey.arrowRight ||
            event.logicalKey == LogicalKeyboardKey.arrowUp ||
            event.logicalKey == LogicalKeyboardKey.arrowDown)) {
      widget.onNavigation();
      // Menus and route returns explicitly request these nodes. That transfer
      // does not clear Flutter's directional history, so reversing an earlier
      // Up could pop this same recent node instead of entering the grid below.
      final scope = node.nearestScope;
      if (scope != null) {
        FocusTraversalGroup.maybeOfNode(node)?.invalidateScopeData(scope);
      }
    }
    return KeyEventResult.ignored;
  }

  String _caption(History entry) {
    final item = entry.bangumiItem;
    final name = item.nameCn.isEmpty ? item.name : item.nameCn;
    final progress = entry.progresses[entry.lastWatchEpisode]?.progress;
    final time = progress == null || progress.inSeconds <= 0
        ? ''
        : " · ${progress.inMinutes}:${progress.inSeconds.remainder(60).toString().padLeft(2, '0')}";
    return '$name · ${entry.lastWatchEpisodeName}$time';
  }

  @override
  Widget build(BuildContext context) {
    final entries = widget.entries;
    _visibleIds = entries.map((entry) => entry.bangumiItem.id).toSet();
    _schedulePrune();
    if (entries.isEmpty) return const SizedBox.shrink();
    return SizedBox(
      height: 44,
      child: Row(
        children: [
          const Text('最近观看', style: TextStyle(fontSize: 13)),
          const SizedBox(width: 12),
          for (final entry in entries)
            Flexible(
              child: Padding(
                padding: const EdgeInsets.only(right: 8),
                child: TvFocusableSurface(
                  key: ValueKey(entry.bangumiItem.id),
                  focusScale: 1,
                  borderRadius: 8,
                  onKeyEvent: (node, event) => _key(entry, node, event),
                  focusNode: TvDesktopNavigation.registerHomeFocus(
                    _nodes.putIfAbsent(
                      entry.bangumiItem.id,
                      () => FocusNode(
                        debugLabel: 'TV recent ${entry.bangumiItem.id}',
                      ),
                    ),
                    TvHomeFocusIdentity.recent(entry.bangumiItem.id),
                  ),
                  onFocusChange: (focused) {
                    if (!focused && _pressed == _nodes[entry.bangumiItem.id]) {
                      _resetPress();
                    }
                    if (focused) tvArtworkController.select(entry.bangumiItem);
                  },
                  onPressed: () =>
                      unawaited(_open(entry, _nodes[entry.bangumiItem.id]!)),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    child: Text(
                      _caption(entry),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
