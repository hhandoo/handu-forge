import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../tokens.dart';
import 'toolbar.dart';

/// A short message about something that just happened.
@immutable
class HdsToast {
  const HdsToast({required this.message, this.isError = false, this.actionLabel, this.onAction})
    : assert((actionLabel == null) == (onAction == null), 'an action needs a label and a callback');

  final String message;

  /// Shown in the danger colour and for longer.
  final bool isError;
  final String? actionLabel;
  final VoidCallback? onAction;
}

/// Shows the [toasts] at the bottom right of [child], above the status bar:
/// at most three, the newest at the bottom.
///
/// An information goes away after 4 s and an error after 15 s. The time does
/// not run while the pointer or the keyboard focus is on the toast, and
/// starts again afterwards. The same message shown again restarts its time
/// instead of adding a second one. Needs an [Overlay] above it, for tooltips.
class HdsToastHost extends StatefulWidget {
  const HdsToastHost({super.key, required this.toasts, required this.child});

  final Stream<HdsToast> toasts;
  final Widget child;

  static const int maxShown = 3;
  static const Duration infoTime = Duration(seconds: 4);
  static const Duration errorTime = Duration(seconds: 15);

  @override
  State<HdsToastHost> createState() => _HdsToastHostState();
}

class _Shown {
  _Shown(this.toast);

  HdsToast toast;
  Timer? timer;
  bool hovered = false;
  bool focused = false;
}

class _HdsToastHostState extends State<HdsToastHost> {
  final List<_Shown> _shown = <_Shown>[];
  StreamSubscription<HdsToast>? _sub;

  @override
  void initState() {
    super.initState();
    _sub = widget.toasts.listen(_add);
  }

  @override
  void didUpdateWidget(HdsToastHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.toasts != widget.toasts) {
      unawaited(_sub?.cancel());
      _sub = widget.toasts.listen(_add);
    }
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    for (final s in _shown) {
      s.timer?.cancel();
    }
    super.dispose();
  }

  void _add(HdsToast toast) {
    if (!mounted) {
      return;
    }
    setState(() {
      final same = _shown.where((_Shown s) => s.toast.message == toast.message && s.toast.isError == toast.isError).firstOrNull;
      if (same != null) {
        // The newer one's action, which may close over newer state.
        same.toast = toast;
        _run(same);
        return;
      }
      final entry = _Shown(toast);
      _shown.add(entry);
      _run(entry);
      while (_shown.length > HdsToastHost.maxShown) {
        _shown.removeAt(0).timer?.cancel();
      }
    });
  }

  /// Starts the time of [s], or stops it while someone is on the toast.
  void _run(_Shown s) {
    s.timer?.cancel();
    s.timer = s.hovered || s.focused ? null : Timer(s.toast.isError ? HdsToastHost.errorTime : HdsToastHost.infoTime, () => _remove(s));
  }

  void _remove(_Shown s) {
    s.timer?.cancel();
    if (mounted) {
      setState(() => _shown.remove(s));
    }
  }

  @override
  Widget build(BuildContext context) => Stack(
    children: <Widget>[
      Positioned.fill(child: widget.child),
      if (_shown.isNotEmpty)
        Positioned(
          right: HdsSpace.xl,
          left: HdsSpace.xl,
          bottom: HdsSize.statusBarHeight + HdsSpace.xl,
          child: Align(
            alignment: Alignment.bottomRight,
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: HdsSize.toastMaxWidth),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: <Widget>[
                  for (final s in _shown)
                    Padding(
                      key: ObjectKey(s),
                      padding: const EdgeInsets.only(top: HdsSpace.md),
                      child: _card(context, s),
                    ),
                ],
              ),
            ),
          ),
        ),
    ],
  );

  Widget _card(BuildContext context, _Shown s) {
    final c = context.hds;
    final t = s.toast;
    return MouseRegion(
      onEnter: (_) {
        s.hovered = true;
        _run(s);
      },
      onExit: (_) {
        s.hovered = false;
        _run(s);
      },
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onFocusChange: (bool v) {
          s.focused = v;
          _run(s);
        },
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: c.popover,
            borderRadius: BorderRadius.circular(HdsRadius.md),
            border: Border.all(color: c.border),
            boxShadow: HdsElevation.overlay(Theme.of(context).brightness),
          ),
          child: Material(
            type: MaterialType.transparency,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(HdsSpace.lg, HdsSpace.xs, HdsSpace.xs, HdsSpace.xs),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (t.isError) ...<Widget>[
                    Icon(Icons.error_outline, size: HdsSize.iconMd, color: c.danger),
                    const SizedBox(width: HdsSpace.md),
                  ],
                  Flexible(
                    child: Semantics(
                      container: true,
                      liveRegion: true,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: HdsSpace.xs),
                        child: Text(t.message, maxLines: 6, overflow: TextOverflow.ellipsis),
                      ),
                    ),
                  ),
                  const SizedBox(width: HdsSpace.md),
                  if (t.actionLabel != null)
                    TextButton(
                      onPressed: () {
                        _remove(s);
                        t.onAction!();
                      },
                      child: Text(t.actionLabel!),
                    ),
                  ToolbarIconButton(icon: Icons.close, tooltip: 'Dismiss', onPressed: () => _remove(s)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
