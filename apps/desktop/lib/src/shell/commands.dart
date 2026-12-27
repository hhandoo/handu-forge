import 'dart:async';
import 'dart:math' as math;

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';

/// A user-invocable command, shared by menus, shortcuts and the palette.
class AppCommand {
  const AppCommand({
    required this.id,
    required this.label,
    required this.run,
    this.category = 'General',
    this.shortcut,
    this.enabled = true,
  });

  final String id;
  final String label;
  final String category;
  final SingleActivator? shortcut;
  final bool enabled;
  final FutureOr<void> Function() run;

  /// A copy whose [run] reports failures, synchronous or asynchronous, to
  /// [onError]. Menus, shortcuts and the palette never await commands, so
  /// without this an error would escape as an unhandled exception.
  AppCommand guarded(void Function(Object error) onError) {
    final action = run;
    return AppCommand(
      id: id,
      label: label,
      category: category,
      shortcut: shortcut,
      enabled: enabled,
      run: () => unawaited(Future<void>.sync(action).catchError(onError)),
    );
  }

  String get shortcutLabel {
    final s = shortcut;
    if (s == null) {
      return '';
    }
    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    final parts = <String>[
      if (s.control) mac ? '⌃' : 'Ctrl',
      if (s.meta) mac ? '⌘' : 'Meta',
      if (s.alt) mac ? '⌥' : 'Alt',
      if (s.shift) mac ? '⇧' : 'Shift',
      _keyLabel(s.trigger),
    ];
    return parts.join(mac ? '' : '+');
  }

  static String _keyLabel(LogicalKeyboardKey k) {
    if (k == LogicalKeyboardKey.comma) {
      return ',';
    }
    if (k == LogicalKeyboardKey.enter) {
      return 'Enter';
    }
    return k.keyLabel.toUpperCase();
  }
}

/// Primary modifier: Cmd on macOS, Ctrl elsewhere.
SingleActivator primary(LogicalKeyboardKey key, {bool shift = false}) {
  final mac = defaultTargetPlatform == TargetPlatform.macOS;
  return SingleActivator(key, control: !mac, meta: mac, shift: shift);
}

/// Searchable command palette (Ctrl/Cmd+Shift+P).
Future<void> showCommandPalette(BuildContext context, List<AppCommand> commands) async {
  final chosen = await showDialog<AppCommand>(
    context: context,
    barrierColor: context.hds.scrim,
    builder: (BuildContext ctx) => _Palette(commands: commands.where((AppCommand c) => c.enabled).toList()),
  );
  await chosen?.run();
}

class _Palette extends StatefulWidget {
  const _Palette({required this.commands});

  final List<AppCommand> commands;

  @override
  State<_Palette> createState() => _PaletteState();
}

class _PaletteState extends State<_Palette> {
  /// 32, or more where the system's text is larger.
  double get _rowHeight {
    final line = MediaQuery.textScalerOf(context).scale(HdsType.body) * 1.4;
    return math.max(32, line + HdsSpace.lg);
  }

  final ScrollController _scroll = ScrollController();
  String _query = '';
  int _index = 0;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  List<AppCommand> get _matches {
    final q = _query.toLowerCase().trim();
    if (q.isEmpty) {
      return widget.commands;
    }
    final words = q.split(RegExp(r'\s+'));
    return widget.commands.where((AppCommand c) {
      final hay = '${c.category} ${c.label}'.toLowerCase();
      return words.every(hay.contains);
    }).toList();
  }

  void _move(int delta) {
    final count = _matches.length;
    if (count == 0) {
      return;
    }
    setState(() => _index = (_index + delta).clamp(0, count - 1));
    // Rows that are off the screen are not built, so the place is computed
    // instead of asked for with ensureVisible.
    if (_scroll.hasClients) {
      final p = _scroll.position;
      final height = _rowHeight;
      final top = _index * height;
      final bottom = top + height + 2 * HdsSpace.xs;
      if (top < p.pixels) {
        _scroll.jumpTo(top);
      } else if (bottom > p.pixels + p.viewportDimension) {
        _scroll.jumpTo(bottom - p.viewportDimension);
      }
    }
  }

  void _run() {
    final matches = _matches;
    if (matches.isNotEmpty) {
      Navigator.pop(context, matches[_index]);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final matches = _matches;
    return Align(
      key: const ValueKey<String>('command-palette'),
      alignment: const Alignment(0, -0.6),
      child: Container(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 420),
        margin: const EdgeInsets.all(HdsSpace.xxl),
        decoration: BoxDecoration(
          color: c.popover,
          borderRadius: BorderRadius.circular(HdsRadius.xl),
          border: Border.all(color: c.border),
          boxShadow: HdsElevation.dialog,
        ),
        child: Material(
          type: MaterialType.transparency,
          child: CallbackShortcuts(
            bindings: <ShortcutActivator, VoidCallback>{
              const SingleActivator(LogicalKeyboardKey.arrowDown): () => _move(1),
              const SingleActivator(LogicalKeyboardKey.arrowUp): () => _move(-1),
              const SingleActivator(LogicalKeyboardKey.enter): _run,
            },
            child: Column(
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.all(HdsSpace.md),
                  child: Semantics(
                    label: 'Search commands',
                    child: TextField(
                      autofocus: true,
                      decoration: const InputDecoration(
                        hintText: 'Search or run a command',
                        prefixIcon: Icon(Icons.search, size: HdsSize.iconMd),
                      ),
                      onChanged: (String v) {
                        setState(() {
                          _query = v;
                          _index = 0;
                        });
                        if (_scroll.hasClients) {
                          _scroll.jumpTo(0);
                        }
                      },
                    ),
                  ),
                ),
                const Divider(),
                Expanded(
                  child: matches.isEmpty
                      ? Center(
                          child: Text('No matching commands', style: TextStyle(color: c.textMuted)),
                        )
                      : ListView.builder(
                          controller: _scroll,
                          padding: const EdgeInsets.all(HdsSpace.xs),
                          itemCount: matches.length,
                          itemExtent: _rowHeight,
                          itemBuilder: (BuildContext context, int i) => _row(context, matches[i], i),
                        ),
                ),
                const Divider(),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.md),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Wrap(
                      spacing: HdsSpace.xl,
                      runSpacing: HdsSpace.xs,
                      children: <Widget>[
                        for (final (key, what) in const <(String, String)>[('↑↓', 'Move'), ('Enter', 'Run'), ('Esc', 'Close')])
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              KeyHint(key),
                              const SizedBox(width: HdsSpace.sm),
                              Text(what, style: context.text.bodySmall?.copyWith(color: c.textMuted)),
                            ],
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _row(BuildContext context, AppCommand cmd, int i) {
    final c = context.hds;
    final active = i == _index;
    // The keyboard stays in the search field; the arrow keys choose.
    return ExcludeFocus(
      child: HdsPressable(
        onPressed: () => Navigator.pop(context, cmd),
        selected: active,
        marker: true,
        hoverColor: c.hover,
        padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg),
        child: SizedBox(
          height: _rowHeight,
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  cmd.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: active ? const TextStyle(fontWeight: FontWeight.w500) : null,
                ),
              ),
              const SizedBox(width: HdsSpace.lg),
              Text(cmd.category, style: context.text.bodySmall?.copyWith(color: c.textMuted)),
              SizedBox(
                width: MediaQuery.textScalerOf(context).scale(116),
                child: cmd.shortcut == null ? null : Align(alignment: AlignmentDirectional.centerEnd, child: KeyHint(cmd.shortcutLabel)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
