import 'dart:math' as math;
import 'dart:ui' show PointMode;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../tokens.dart';

/// How much of a box is drawn: at a small zoom its text cannot be read, and
/// there are more boxes in view.
enum DiagramDetail {
  full,

  /// Below 50 %: the name and what matters most.
  compact,

  /// Below 25 %: only a frame and a name, drawn by the canvas.
  outline;

  static DiagramDetail at(double scale) => scale >= 0.5
      ? full
      : scale >= 0.25
      ? compact
      : outline;
}

/// Finds the boxes in an area or below a point without looking at all of
/// them. Boxes go by their number; a higher one lies above a lower one.
class DiagramIndex {
  DiagramIndex(Iterable<Rect> rects, {this.cell = 512}) : _rects = List<Rect>.of(rects) {
    for (var i = 0; i < _rects.length; i++) {
      _each(_rects[i], (List<int> at) => at.add(i));
    }
  }

  /// Edge of the squares the plane is divided into, in scene units.
  final double cell;
  final List<Rect> _rects;
  final Map<(int, int), List<int>> _cells = <(int, int), List<int>>{};

  int get length => _rects.length;

  /// The boxes as they are now; a later [move] does not change the list.
  List<Rect> get rects => List<Rect>.unmodifiable(_rects);
  Rect operator [](int i) => _rects[i];

  void _each(Rect r, void Function(List<int> at) visit) {
    for (var x = (r.left / cell).floor(); x <= (r.right / cell).floor(); x++) {
      for (var y = (r.top / cell).floor(); y <= (r.bottom / cell).floor(); y++) {
        visit(_cells[(x, y)] ??= <int>[]);
      }
    }
  }

  /// The boxes that overlap [area], in their order.
  List<int> query(Rect area) {
    if (area.isEmpty) {
      return const <int>[];
    }
    // More squares than boxes: looking at each box is less work.
    if ((area.width / cell + 2) * (area.height / cell + 2) > _rects.length) {
      return <int>[
        for (var i = 0; i < _rects.length; i++)
          if (_rects[i].overlaps(area)) i,
      ];
    }
    final found = <int>{};
    for (var x = (area.left / cell).floor(); x <= (area.right / cell).floor(); x++) {
      for (var y = (area.top / cell).floor(); y <= (area.bottom / cell).floor(); y++) {
        for (final i in _cells[(x, y)] ?? const <int>[]) {
          if (_rects[i].overlaps(area)) {
            found.add(i);
          }
        }
      }
    }
    return found.toList()..sort();
  }

  /// The topmost box at [at].
  int? hit(Offset at) {
    int? top;
    for (final i in _cells[((at.dx / cell).floor(), (at.dy / cell).floor())] ?? const <int>[]) {
      if (_rects[i].contains(at) && (top == null || i > top)) {
        top = i;
      }
    }
    return top;
  }

  void move(int i, Rect to) {
    if (_rects[i] == to) {
      return;
    }
    _each(_rects[i], (List<int> at) => at.remove(i));
    _rects[i] = to;
    _each(to, (List<int> at) => at.add(i));
  }
}

/// A box as [DiagramDetail.outline] shows it.
@immutable
class DiagramOutline {
  const DiagramOutline({required this.label, required this.fill, required this.border, required this.text, this.strong = false});

  final String label;
  final Color fill;
  final Color border;
  final Color text;

  /// A heavier frame.
  final bool strong;
}

/// The boxes of a diagram that can be large. Only those in view are built.
///
/// Built boxes handle their own gestures. At [DiagramDetail.outline] there is
/// nothing to tap, so the canvas reports taps and drags with the callbacks.
class DiagramNodes {
  const DiagramNodes({
    required this.index,
    required this.builder,
    required this.outline,
    this.alwaysBuild = const <int>{},
    this.onTap,
    this.onDragStart,
    this.onDragUpdate,
    this.onDragEnd,
  });

  final DiagramIndex index;
  final Widget Function(BuildContext context, int i, DiagramDetail detail) builder;
  final DiagramOutline Function(int i) outline;

  /// Boxes that stay built out of view and at any zoom, because a gesture of
  /// theirs is under way. Others that move with them need not be here.
  final Set<int> alwaysBuild;
  final ValueChanged<int>? onTap;
  final ValueChanged<int>? onDragStart;

  /// How far the pointer went since the last call, in scene units.
  final ValueChanged<Offset>? onDragUpdate;
  final VoidCallback? onDragEnd;
}

/// The pan-and-zoom drawing surface shared by the Data Modeler and the
/// pipeline editor (ADR-0052). It draws the dotted grid, the [edges]
/// painter above it, then [nodes] and [children] (usually [Positioned] boxes)
/// in scene coordinates. Gestures inside children win over panning, so boxes
/// can be dragged while the empty surface pans.
class DiagramCanvas extends StatelessWidget {
  const DiagramCanvas({
    super.key,
    required this.transform,
    required this.sceneSize,
    this.children = const <Widget>[],
    this.nodes,
    this.edges,
    this.onBackgroundTap,
    this.onBackgroundDoubleTap,
    this.gridStep = 32,
    this.minScale = 0.2,
    this.maxScale = 2.5,
    this.viewerKey,
  });

  final TransformationController transform;

  /// How large the drawing area is, in scene units.
  final Size sceneSize;
  final List<Widget> children;

  /// Boxes of which only the visible ones are built, below [children].
  final DiagramNodes? nodes;

  /// Painted above the grid and below the boxes (lines between them).
  final CustomPainter? edges;

  /// A tap or double tap on the empty surface, in scene coordinates.
  final ValueChanged<Offset>? onBackgroundTap;
  final ValueChanged<Offset>? onBackgroundDoubleTap;
  final double gridStep;
  final double minScale;
  final double maxScale;

  /// Key of the viewer, for [DiagramCanvas.toScene].
  final GlobalKey? viewerKey;

  /// [global] in scene coordinates of the canvas whose viewer has [viewerKey].
  static Offset? toScene(GlobalKey viewerKey, TransformationController transform, Offset global) {
    final box = viewerKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) {
      return null;
    }
    return transform.toScene(box.globalToLocal(global));
  }

  /// The box drawn as an outline at [scene]. Boxes with widgets are not
  /// found: they answer for themselves.
  int? _outlineAt(Offset scene) =>
      DiagramDetail.at(transform.value.getMaxScaleOnAxis()) == DiagramDetail.outline ? nodes?.index.hit(scene) : null;

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: context.hds.canvas,
    child: LayoutBuilder(builder: (BuildContext context, BoxConstraints box) => _viewer(context, box.biggest)),
  );

  Widget _viewer(BuildContext context, Size viewport) {
    final nodes = this.nodes;
    final tap = onBackgroundTap;
    final doubleTap = onBackgroundDoubleTap;
    Widget background = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: tap == null && nodes?.onTap == null
          ? null
          : (TapUpDetails d) {
              final i = _outlineAt(d.localPosition);
              i == null ? tap?.call(d.localPosition) : nodes?.onTap?.call(i);
            },
      onDoubleTapDown: doubleTap == null
          ? null
          : (TapDownDetails d) {
              if (_outlineAt(d.localPosition) == null) {
                doubleTap(d.localPosition);
              }
            },
      child: CustomPaint(
        painter: DiagramGridPainter(
          step: gridStep,
          color: context.hds.border.withValues(alpha: 0.35),
          transform: transform,
          viewport: viewport,
        ),
        foregroundPainter: edges,
      ),
    );
    if (nodes != null) {
      background = RawGestureDetector(
        gestures: <Type, GestureRecognizerFactory>{
          _OutlineDragRecognizer: GestureRecognizerFactoryWithHandlers<_OutlineDragRecognizer>(_OutlineDragRecognizer.new, (
            _OutlineDragRecognizer r,
          ) {
            r
              ..starts = ((Offset at) => _outlineAt(at) != null)
              // From where the button went down, or the box slips away from
              // the pointer by the distance that makes it a drag.
              ..dragStartBehavior = DragStartBehavior.down
              ..onStart = (DragStartDetails d) {
                if (nodes.index.hit(d.localPosition) case final int i) {
                  nodes.onDragStart?.call(i);
                }
              }
              ..onUpdate = ((DragUpdateDetails d) => nodes.onDragUpdate?.call(d.delta))
              ..onEnd = ((_) => nodes.onDragEnd?.call());
          }),
        },
        child: background,
      );
    }
    return InteractiveViewer(
      key: viewerKey,
      transformationController: transform,
      constrained: false,
      minScale: minScale,
      maxScale: maxScale,
      boundaryMargin: const EdgeInsets.all(400),
      child: SizedBox(
        width: sceneSize.width,
        height: sceneSize.height,
        child: Stack(
          children: <Widget>[
            Positioned.fill(child: background),
            if (nodes != null)
              Positioned.fill(
                child: _LazyNodes(nodes: nodes, transform: transform, viewport: viewport),
              ),
            ...children,
          ],
        ),
      ),
    );
  }
}

/// Drags that start on a box drawn as an outline; all others are for the
/// viewer, which pans.
class _OutlineDragRecognizer extends PanGestureRecognizer {
  bool Function(Offset local) starts = (_) => false;

  @override
  bool isPointerAllowed(PointerEvent event) => starts(event.localPosition) && super.isPointerAllowed(event);

  /// Two fingers on a trackpad pan and zoom the view.
  @override
  bool isPointerPanZoomAllowed(PointerPanZoomStartEvent event) => false;
}

/// The boxes in view, with a margin of about one box. Panning and zooming
/// build again only when other boxes, or more or less of them, are to be seen.
class _LazyNodes extends StatefulWidget {
  const _LazyNodes({required this.nodes, required this.transform, required this.viewport});

  final DiagramNodes nodes;
  final TransformationController transform;
  final Size viewport;

  @override
  State<_LazyNodes> createState() => _LazyNodesState();
}

class _LazyNodesState extends State<_LazyNodes> {
  static const double _margin = 240;

  /// Names are not drawn where they would be smaller than about 5 px.
  static const double _smallestNamed = 0.12;
  List<int> _shown = const <int>[];
  DiagramDetail _detail = DiagramDetail.full;
  final Map<(String, Color, double), TextPainter> _names = <(String, Color, double), TextPainter>{};

  @override
  void initState() {
    super.initState();
    widget.transform.addListener(_onTransform);
    _look();
  }

  @override
  void didUpdateWidget(_LazyNodes old) {
    super.didUpdateWidget(old);
    if (old.transform != widget.transform) {
      old.transform.removeListener(_onTransform);
      widget.transform.addListener(_onTransform);
    }
    _look();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _forgetNames();
  }

  @override
  void dispose() {
    widget.transform.removeListener(_onTransform);
    _forgetNames();
    super.dispose();
  }

  void _forgetNames() {
    for (final p in _names.values) {
      p.dispose();
    }
    _names.clear();
  }

  /// Whether other boxes are to be built than before.
  bool _look() {
    final nodes = widget.nodes;
    final detail = DiagramDetail.at(widget.transform.value.getMaxScaleOnAxis());
    final shown = <int>{
      if (detail != DiagramDetail.outline) ...nodes.index.query(visibleScene(widget.transform.value, widget.viewport).inflate(_margin)),
      for (final i in nodes.alwaysBuild)
        if (i < nodes.index.length) i,
    }.toList()..sort();
    if (detail == _detail && listEquals(shown, _shown)) {
      return false;
    }
    _shown = shown;
    _detail = detail;
    return true;
  }

  void _onTransform() {
    if (_look()) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final nodes = widget.nodes;
    return Stack(
      children: <Widget>[
        if (_detail == DiagramDetail.outline)
          Positioned.fill(
            child: CustomPaint(
              painter: _OutlinePainter(nodes: nodes, transform: widget.transform, viewport: widget.viewport, name: _name),
            ),
          ),
        for (final i in _shown)
          Positioned.fromRect(
            key: ValueKey<int>(i),
            rect: nodes.index[i],
            child: RepaintBoundary(child: nodes.builder(context, i, _detail)),
          ),
      ],
    );
  }

  /// The name laid out for a box [width] wide; null where it is too small.
  TextPainter? _name(DiagramOutline o, double width, double scale) {
    if (scale < _smallestNamed) {
      return null;
    }
    // In scene units: at most 11 px on the screen.
    return _names[(o.label, o.text, width)] ??= TextPainter(
      text: TextSpan(
        text: o.label,
        style: HdsFonts.sansStyle(size: 44, weight: FontWeight.w600, color: o.text, height: 1.1),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: math.max(0, width - 24));
  }
}

class _OutlinePainter extends CustomPainter {
  _OutlinePainter({required this.nodes, required this.transform, required this.viewport, required this.name}) : super(repaint: transform);

  final DiagramNodes nodes;
  final TransformationController transform;
  final Size viewport;
  final TextPainter? Function(DiagramOutline o, double width, double scale) name;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = transform.value.getMaxScaleOnAxis();
    for (final i in nodes.index.query(visibleScene(transform.value, viewport))) {
      if (nodes.alwaysBuild.contains(i)) {
        continue;
      }
      final r = nodes.index[i];
      final o = nodes.outline(i);
      // Frames keep their width on the screen, or they would vanish.
      final line = (o.strong ? 2 : 1) / scale;
      final shape = RRect.fromRectAndRadius(r.deflate(line / 2), const Radius.circular(HdsRadius.lg));
      canvas
        ..drawRRect(shape, Paint()..color = o.fill)
        ..drawRRect(
          shape,
          Paint()
            ..color = o.border
            ..style = PaintingStyle.stroke
            ..strokeWidth = line,
        );
      final text = name(o, r.width, scale);
      if (text != null && text.height <= r.height) {
        text.paint(canvas, r.topLeft + const Offset(12, 6));
      }
    }
  }

  @override
  bool shouldRepaint(_OutlinePainter old) => true;

  /// Taps are for the canvas below.
  @override
  bool? hitTest(Offset position) => false;
}

/// The part of the scene that a viewport shows.
Rect visibleScene(Matrix4 transform, Size viewport) => MatrixUtils.inverseTransformRect(transform, Offset.zero & viewport);

/// Dots every [step] scene units, in the visible part only.
class DiagramGridPainter extends CustomPainter {
  DiagramGridPainter({required this.step, required this.color, required this.transform, required this.viewport})
    : super(repaint: transform);

  final double step;
  final Color color;
  final TransformationController transform;
  final Size viewport;

  /// Below this zoom the dots would run together.
  static const double smallestScale = 0.3;

  @override
  void paint(Canvas canvas, Size size) {
    if (transform.value.getMaxScaleOnAxis() < smallestScale) {
      return;
    }
    final area = visibleScene(transform.value, viewport).inflate(step).intersect(Offset.zero & size);
    if (area.isEmpty) {
      return;
    }
    final dots = <Offset>[
      for (var x = (area.left / step).ceil() * step; x < area.right; x += step)
        for (var y = (area.top / step).ceil() * step; y < area.bottom; y += step) Offset(x, y),
    ];
    canvas.drawPoints(
      PointMode.points,
      dots,
      Paint()
        ..color = color
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(DiagramGridPainter old) =>
      old.step != step || old.color != color || old.transform != transform || old.viewport != viewport;
}

/// The smallest rectangle around [rects], or null when there are none.
Rect? diagramBounds(Iterable<Rect> rects) {
  Rect? out;
  for (final r in rects) {
    out = out == null ? r : out.expandToInclude(r);
  }
  return out;
}

/// A transform that shows all of [rects] inside [viewport], at most at 100 %
/// and at least at [minScale].
///
/// When a box would end up below the [DiagramMinimap] in the bottom right
/// corner, the diagram goes above or beside the map, where it is larger. Pass
/// whether the map is shown as [overview]; by default it is taken to be there
/// in a viewport at least twice its size.
Matrix4 fitDiagram(Iterable<Rect> rects, Size viewport, {bool? overview, double minScale = 0.2}) {
  final bounds = diagramBounds(rects);
  if (bounds == null || viewport.isEmpty) {
    return Matrix4.identity();
  }
  final world = bounds.inflate(40);
  const map = DiagramMinimap.size;
  final whole = _fitInto(world, viewport, minScale);
  if (!(overview ?? (viewport.width >= map.width * 2 && viewport.height >= map.height * 2))) {
    return whole;
  }
  // The map keeps at most this distance from the edges.
  const margin = HdsSpace.lg;
  final corner = Rect.fromLTRB(viewport.width - map.width - margin, viewport.height - map.height - margin, viewport.width, viewport.height);
  if (!rects.any((Rect r) => MatrixUtils.transformRect(whole, r).overlaps(corner))) {
    return whole;
  }
  final above = _fitInto(world, Size(viewport.width, corner.top), minScale);
  final beside = _fitInto(world, Size(corner.left, viewport.height), minScale);
  return beside.getMaxScaleOnAxis() > above.getMaxScaleOnAxis() ? beside : above;
}

/// A transform that shows [world] in the middle of the top left [area].
Matrix4 _fitInto(Rect world, Size area, double minScale) {
  final scale = math.min(area.width / world.width, area.height / world.height).clamp(minScale, 1.0);
  return centreDiagramOn(world, area, scale);
}

/// A transform that centres [r] at [zoom]. All axes are scaled alike, as
/// [Matrix4.getMaxScaleOnAxis] tells the zoom from the largest.
Matrix4 centreDiagramOn(Rect r, Size viewport, double zoom) => Matrix4.identity()
  ..translateByDouble(viewport.width / 2 - r.center.dx * zoom, viewport.height / 2 - r.center.dy * zoom, 0, 1)
  ..scaleByDouble(zoom, zoom, zoom, 1);

/// An overview of the boxes of a diagram with the visible area; tapping or
/// dragging moves the view there.
class DiagramMinimap extends StatelessWidget {
  const DiagramMinimap({super.key, required this.boxes, required this.transform, required this.viewport, this.label = 'Overview'});

  final List<Rect> boxes;
  final TransformationController transform;
  final Size viewport;
  final String label;

  static const Size size = Size(180, 120);

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final bounds = diagramBounds(boxes);
    if (bounds == null) {
      return const SizedBox.shrink();
    }
    final world = bounds.inflate(80);
    final scale = math.min(size.width / world.width, size.height / world.height);

    void jump(Offset local) {
      final scene = world.topLeft + local / scale;
      transform.value = centreDiagramOn(Rect.fromCenter(center: scene, width: 0, height: 0), viewport, transform.value.getMaxScaleOnAxis());
    }

    return Semantics(
      label: label,
      child: Container(
        width: size.width,
        height: size.height,
        decoration: BoxDecoration(
          color: c.panel.withValues(alpha: 0.92),
          border: Border.all(color: c.border),
          borderRadius: BorderRadius.circular(HdsRadius.md),
        ),
        child: GestureDetector(
          onTapDown: (TapDownDetails d) => jump(d.localPosition),
          onPanUpdate: (DragUpdateDetails d) => jump(d.localPosition),
          // The boxes are painted once, and the frame above them on every move.
          child: Stack(
            children: <Widget>[
              Positioned.fill(
                child: RepaintBoundary(
                  child: CustomPaint(
                    painter: _MinimapBoxes(boxes: boxes, world: world, scale: scale, fill: c.textMuted.withValues(alpha: 0.5)),
                  ),
                ),
              ),
              Positioned.fill(
                child: CustomPaint(
                  painter: _MinimapFrame(transform: transform, viewport: viewport, world: world, scale: scale, color: c.accent),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Rect _onMap(Rect r, Rect world, double scale) => (r.topLeft - world.topLeft) * scale & r.size * scale;

class _MinimapBoxes extends CustomPainter {
  _MinimapBoxes({required this.boxes, required this.world, required this.scale, required this.fill});

  final List<Rect> boxes;
  final Rect world;
  final double scale;
  final Color fill;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);
    final p = Paint()..color = fill;
    for (final b in boxes) {
      canvas.drawRect(_onMap(b, world, scale), p);
    }
  }

  @override
  bool shouldRepaint(_MinimapBoxes old) => old.scale != scale || old.world != world || old.fill != fill || !listEquals(old.boxes, boxes);
}

class _MinimapFrame extends CustomPainter {
  _MinimapFrame({required this.transform, required this.viewport, required this.world, required this.scale, required this.color})
    : super(repaint: transform);

  final TransformationController transform;
  final Size viewport;
  final Rect world;
  final double scale;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas
      ..clipRect(Offset.zero & size)
      ..drawRect(
        _onMap(visibleScene(transform.value, viewport), world, scale),
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
  }

  @override
  bool shouldRepaint(_MinimapFrame old) => true;
}
