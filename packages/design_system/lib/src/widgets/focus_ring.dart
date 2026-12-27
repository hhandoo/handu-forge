import 'dart:ui' show SemanticsRole;

import 'package:material_ui/material_ui.dart';

import '../tokens.dart';

/// Paints a 2 px opaque ring over [child] while [focused] and the keyboard is
/// in use. It takes no layout space, so nothing moves when it appears.
class HdsFocusRing extends StatefulWidget {
  const HdsFocusRing({super.key, required this.focused, required this.child, this.radius = HdsRadius.md, this.inset = true, this.color});

  final bool focused;
  final Widget child;
  final double radius;

  /// Draws the ring inside the child's edge, where a scrolling list or a
  /// neighbour cannot cut it off. False draws it just outside.
  final bool inset;

  /// Defaults to the theme's focus ring. Gold fills need the text colour.
  final Color? color;

  @override
  State<HdsFocusRing> createState() => _HdsFocusRingState();
}

class _HdsFocusRingState extends State<HdsFocusRing> {
  @override
  void initState() {
    super.initState();
    FocusManager.instance.addHighlightModeListener(_onMode);
  }

  @override
  void dispose() {
    FocusManager.instance.removeHighlightModeListener(_onMode);
    super.dispose();
  }

  void _onMode(FocusHighlightMode _) {
    if (mounted && widget.focused) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final show = widget.focused && FocusManager.instance.highlightMode == FocusHighlightMode.traditional;
    return CustomPaint(
      foregroundPainter: show
          ? _RingPainter(color: widget.color ?? context.hds.focusRing, radius: widget.radius, inset: widget.inset)
          : null,
      child: widget.child,
    );
  }
}

class _RingPainter extends CustomPainter {
  const _RingPainter({required this.color, required this.radius, required this.inset});

  final Color color;
  final double radius;
  final bool inset;

  @override
  void paint(Canvas canvas, Size size) {
    final shift = inset ? -HdsSize.focusWidth / 2 : HdsSize.focusWidth / 2;
    final corner = radius == 0 ? Radius.zero : Radius.circular((radius + shift).clamp(0, double.infinity));
    canvas.drawRRect(
      RRect.fromRectAndRadius((Offset.zero & size).inflate(shift), corner),
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = HdsSize.focusWidth,
    );
  }

  // Nothing to hit: the child below takes the pointer.
  @override
  bool? hitTest(Offset position) => false;

  @override
  bool shouldRepaint(_RingPainter old) => old.color != color || old.radius != radius || old.inset != inset;
}

/// A row, tile or tab that can be pressed: hover, selection, focus ring,
/// Enter and Space, and what a screen reader needs. Use it instead of a bare
/// [InkWell] or [GestureDetector]. Without [onPressed] it is disabled.
class HdsPressable extends StatefulWidget {
  const HdsPressable({
    super.key,
    required this.child,
    this.onPressed,
    this.onDoubleTap,
    this.onSecondaryTapUp,
    this.selected = false,
    this.toggled,
    this.marker = false,
    this.radius = HdsRadius.md,
    this.padding = EdgeInsets.zero,
    this.fill,
    this.hoverColor,
    this.ringColor,
    this.semanticsLabel,
    this.tooltip,
    this.focusNode,
    this.autofocus = false,
    this.semanticsRole = SemanticsRole.none,
  });

  final Widget child;
  final VoidCallback? onPressed;

  /// Giving this delays [onPressed] by the double-tap time.
  final VoidCallback? onDoubleTap;
  final GestureTapUpCallback? onSecondaryTapUp;

  /// Draws the neutral selection fill, and is announced.
  final bool selected;

  /// The state of a button that switches something on and off; announced.
  final bool? toggled;

  /// Draws a 2 px gold bar at the left edge while [selected].
  final bool marker;
  final double radius;
  final EdgeInsetsGeometry padding;

  /// The background instead of none or the selection fill.
  final Color? fill;
  final Color? hoverColor;
  final Color? ringColor;

  /// Read before the text of [child]. Put text that it repeats in an
  /// [ExcludeSemantics].
  final String? semanticsLabel;
  final String? tooltip;
  final FocusNode? focusNode;
  final bool autofocus;

  /// For example a tab. With a role it is no longer announced as a button.
  final SemanticsRole semanticsRole;

  @override
  State<HdsPressable> createState() => _HdsPressableState();
}

class _HdsPressableState extends State<HdsPressable> {
  /// Keeps the focus when a tooltip around the [InkWell] comes or goes.
  final GlobalKey _ink = GlobalKey();

  /// Used while the caller gives no node.
  FocusNode? _own;
  late FocusNode _node;

  /// The focus is on this widget itself, not on a button inside it.
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _attach();
  }

  @override
  void didUpdateWidget(HdsPressable oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      _node.removeListener(_onFocus);
      _attach();
    }
  }

  @override
  void dispose() {
    _node.removeListener(_onFocus);
    _own?.dispose();
    super.dispose();
  }

  void _attach() {
    _node = widget.focusNode ?? (_own ??= FocusNode(debugLabel: 'HdsPressable'));
    _node.addListener(_onFocus);
    _focused = _node.hasPrimaryFocus;
  }

  void _onFocus() {
    if (_focused != _node.hasPrimaryFocus) {
      setState(() => _focused = _node.hasPrimaryFocus);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final enabled = widget.onPressed != null;
    final corners = BorderRadius.circular(widget.radius);
    Widget content = Padding(padding: widget.padding, child: widget.child);
    if (widget.marker) {
      content = Stack(
        children: <Widget>[
          content,
          if (widget.selected)
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              child: Center(
                child: SizedBox(width: 2, height: 16, child: ColoredBox(color: c.accent)),
              ),
            ),
        ],
      );
    }
    Widget result = InkWell(
      key: _ink,
      onTap: widget.onPressed,
      onDoubleTap: enabled ? widget.onDoubleTap : null,
      onSecondaryTapUp: widget.onSecondaryTapUp,
      canRequestFocus: enabled,
      focusNode: _node,
      autofocus: widget.autofocus,
      borderRadius: corners,
      hoverColor: widget.hoverColor ?? (widget.selected ? Colors.transparent : c.chromeHover),
      focusColor: Colors.transparent,
      child: content,
    );
    if (widget.tooltip != null) {
      result = Tooltip(message: widget.tooltip!, child: result);
    }
    return Semantics(
      container: true,
      role: widget.semanticsRole,
      button: widget.semanticsRole == SemanticsRole.none,
      enabled: enabled,
      selected: widget.selected ? true : (widget.semanticsRole == SemanticsRole.tab ? false : null),
      toggled: widget.toggled,
      label: widget.semanticsLabel,
      child: HdsFocusRing(
        focused: _focused,
        radius: widget.radius,
        color: widget.ringColor,
        // Its own Material, so hover shows on top of [fill] and a coloured
        // container further up cannot hide it.
        child: Material(
          type: MaterialType.transparency,
          animationDuration: Duration.zero,
          textStyle: DefaultTextStyle.of(context).style,
          child: Ink(
            decoration: BoxDecoration(
              color: widget.fill ?? (widget.selected ? c.selection : null),
              borderRadius: widget.radius == 0 ? null : corners,
            ),
            child: result,
          ),
        ),
      ),
    );
  }
}
