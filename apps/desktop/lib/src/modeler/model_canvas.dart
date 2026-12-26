import 'dart:math' as math;

import 'package:design_system/design_system.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'alignment.dart';
import 'model_doc.dart';
import 'model_index.dart';
import 'model_routes.dart';
import 'modeler_controller.dart';

export 'model_routes.dart' show CardMetrics, freeSpot, modelBounds, relationshipAt, relationshipRoute;

/// Pan/zoom canvas with draggable entity cards and crow's-foot
/// relationship lines. Only the cards in view are built.
class ModelCanvas extends StatefulWidget {
  const ModelCanvas({super.key, required this.controller, required this.transform, this.highlight = const <String>{}, this.focus});

  final ModelerController controller;
  final TransformationController transform;

  /// Entities matching the current search.
  final Set<String> highlight;

  /// When set, all other entities are dimmed.
  final Set<String>? focus;

  /// How far a model can be zoomed out and in. A thousand tables need more
  /// room than a pipeline.
  static const double minScale = 0.03;
  static const double maxScale = 2.5;

  @override
  State<ModelCanvas> createState() => _ModelCanvasState();
}

class _ModelCanvasState extends State<ModelCanvas> {
  final GlobalKey _viewerKey = GlobalKey(debugLabel: 'model-canvas');
  Offset? _lastScene;

  ModelerController get _ctl => widget.controller;

  Offset? _toScene(Offset global) => DiagramCanvas.toScene(_viewerKey, widget.transform, global);

  void _panStart(String id, DragStartDetails d) {
    _lastScene = _toScene(d.globalPosition);
    _ctl.beginDrag(id);
  }

  void _panUpdate(DragUpdateDetails d) {
    final now = _toScene(d.globalPosition);
    final last = _lastScene;
    if (now == null || last == null) {
      return;
    }
    _lastScene = now;
    _ctl.dragBy(now - last);
  }

  void _panEnd() {
    _lastScene = null;
    _ctl.endDrag();
  }

  /// Two fingers on a trackpad pan the view, also from above a table.
  static const Set<PointerDeviceKind> _grabbing = <PointerDeviceKind>{
    PointerDeviceKind.mouse,
    PointerDeviceKind.touch,
    PointerDeviceKind.stylus,
    PointerDeviceKind.invertedStylus,
    PointerDeviceKind.unknown,
  };

  void _select(String id) => _ctl.selectEntity(id, additive: HardwareKeyboard.instance.isShiftPressed);

  void _tapBackground(Offset at) {
    final scale = widget.transform.value.getMaxScaleOnAxis();
    final rel = _ctl.routes.at(
      _ctl.index,
      at,
      // A line far away is as easy to hit as one near by.
      tolerance: 6 / math.min(1, scale),
      straight: DiagramDetail.at(scale) == DiagramDetail.outline,
    );
    if (rel != null) {
      _ctl.selectRelationship(rel);
    } else {
      _ctl.clearSelection();
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (BuildContext context, BoxConstraints box) =>
        ListenableBuilder(listenable: _ctl.moves, builder: (BuildContext context, _) => _canvas(context, box.biggest)),
  );

  Widget _canvas(BuildContext context, Size viewport) {
    final c = context.hds;
    if (_ctl.model == null) {
      return const SizedBox.shrink();
    }
    final index = _ctl.index;
    final entities = index.model.entities;
    final bounds = diagramBounds(index.cards.rects);
    final size = Size(math.max(3000, (bounds?.right ?? 0) + 1200), math.max(2000, (bounds?.bottom ?? 0) + 1200));
    bool dim(String id) => !(widget.focus?.contains(id) ?? true);
    return DiagramCanvas(
      viewerKey: _viewerKey,
      transform: widget.transform,
      sceneSize: size,
      gridStep: ModelerController.grid * 4,
      minScale: ModelCanvas.minScale,
      maxScale: ModelCanvas.maxScale,
      onBackgroundTap: _tapBackground,
      onBackgroundDoubleTap: _ctl.addEntity,
      edges: _ModelPainter(
        index: index,
        routes: _ctl.routes,
        transform: widget.transform,
        viewport: viewport,
        selectedRelationship: _ctl.selectedRelationship,
        selectedEntities: Set<String>.of(_ctl.selectedEntities),
        moving: _ctl.dragged.toSet(),
        focus: widget.focus,
        line: c.textMuted,
        accent: c.accent,
        warning: c.warning,
        guides: _ctl.guides,
      ),
      nodes: DiagramNodes(
        index: index.cards,
        alwaysBuild: <int>{if (_ctl.grabbed case final String id) ?index.numberOf(id)},
        onTap: (int i) => _select(entities[i].id),
        onDragStart: (int i) => _ctl.beginDrag(entities[i].id),
        onDragUpdate: _ctl.dragBy,
        onDragEnd: _ctl.endDrag,
        outline: (int i) {
          final e = entities[i];
          final selected = _ctl.selectedEntities.contains(e.id);
          final faint = dim(e.id) ? 0.25 : 1.0;
          return DiagramOutline(
            label: e.name,
            fill: c.panel.withValues(alpha: faint),
            text: c.text.withValues(alpha: faint),
            border:
                (selected
                        ? c.accent
                        : _ctl.issuesOf(e.id)?.error ?? false
                        ? c.danger
                        : widget.highlight.contains(e.id)
                        ? c.text
                        : c.borderStrong)
                    .withValues(alpha: faint),
            strong: selected || widget.highlight.contains(e.id),
          );
        },
        builder: (BuildContext context, int i, DiagramDetail detail) {
          final e = entities[i];
          final issues = _ctl.issuesOf(e.id);
          return GestureDetector(
            supportedDevices: _grabbing,
            onTap: () => _select(e.id),
            onPanStart: (DragStartDetails d) => _panStart(e.id, d),
            onPanUpdate: _panUpdate,
            onPanEnd: (_) => _panEnd(),
            onPanCancel: _panEnd,
            child: Opacity(
              opacity: dim(e.id) ? 0.25 : 1,
              child: EntityCard(
                entity: e,
                foreignKeys: index.foreignKeysOf(e.id),
                compact: detail != DiagramDetail.full,
                selected: _ctl.selectedEntities.contains(e.id),
                highlighted: widget.highlight.contains(e.id),
                issues: issues?.count ?? 0,
                hasError: issues?.error ?? false,
              ),
            ),
          );
        },
      ),
    );
  }
}

class EntityCard extends StatelessWidget {
  const EntityCard({
    super.key,
    required this.entity,
    this.foreignKeys = const <String>{},
    this.compact = false,
    this.selected = false,
    this.highlighted = false,
    this.issues = 0,
    this.hasError = false,
  });

  final EntityDoc entity;

  /// Ids of the columns that refer to another table.
  final Set<String> foreignKeys;

  /// For a small zoom: a larger name, and of the columns only the keys.
  final bool compact;
  final bool selected;
  final bool highlighted;
  final int issues;

  /// Whether one of the [issues] is an error, not only a warning.
  final bool hasError;

  static IconData roleIcon(String role) => switch (role) {
    'fact' => Icons.functions,
    'dimension' => Icons.view_in_ar_outlined,
    'bridge' => Icons.link,
    _ => Icons.table_chart_outlined,
  };

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final borderColor = selected
        ? c.accent
        : highlighted
        ? c.borderStrong
        : c.border;
    return Semantics(
      label: 'Table ${entity.qualifiedName}',
      selected: selected,
      child: Container(
        decoration: BoxDecoration(
          color: c.panel,
          borderRadius: BorderRadius.circular(HdsRadius.md),
          border: Border.all(color: borderColor, width: selected || highlighted ? 2 : 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Container(
              height: CardMetrics.header - (selected || highlighted ? 2 : 1),
              padding: const EdgeInsets.symmetric(horizontal: HdsSpace.md),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: c.border)),
              ),
              child: Row(
                children: <Widget>[
                  if (!compact) Icon(roleIcon(entity.role), size: HdsSize.iconSm, color: c.textMuted),
                  const SizedBox(width: HdsSpace.sm),
                  Expanded(
                    child: Text(
                      compact ? entity.name : entity.qualifiedName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.text.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        fontSize: compact ? 22 : null,
                        height: compact ? 1.2 : null,
                      ),
                    ),
                  ),
                  if (issues > 0)
                    Tooltip(
                      message: countOf(issues, 'issue'),
                      child: Icon(
                        hasError ? Icons.error_outline : Icons.warning_amber_outlined,
                        size: HdsSize.iconSm,
                        color: hasError ? c.danger : c.warning,
                      ),
                    ),
                ],
              ),
            ),
            for (final col in entity.columns)
              SizedBox(
                height: CardMetrics.row,
                // The others keep their place: lines lead to it.
                child: compact && !col.primaryKey && !foreignKeys.contains(col.id)
                    ? null
                    : Padding(
                        padding: const EdgeInsets.symmetric(horizontal: HdsSpace.md),
                        child: Row(
                          children: <Widget>[
                            SizedBox(
                              width: 18,
                              child: col.primaryKey
                                  ? Icon(Icons.key, size: HdsSize.iconSm, color: c.accent)
                                  : foreignKeys.contains(col.id)
                                  ? Icon(Icons.link, size: HdsSize.iconSm, color: c.textMuted)
                                  : col.expression != null
                                  ? Icon(Icons.functions, size: HdsSize.iconSm, color: c.textMuted)
                                  : null,
                            ),
                            Expanded(
                              child: Text(
                                col.name,
                                overflow: TextOverflow.ellipsis,
                                maxLines: 1,
                                style: context.text.bodySmall?.copyWith(
                                  fontWeight: col.nullable ? FontWeight.normal : FontWeight.w600,
                                  fontSize: compact ? 16 : null,
                                  height: compact ? 1.2 : null,
                                ),
                              ),
                            ),
                            if (!compact) const SizedBox(width: HdsSpace.sm),
                            if (!compact)
                              Flexible(
                                child: Text(
                                  col.dataType,
                                  overflow: TextOverflow.ellipsis,
                                  style: context.mono.copyWith(fontSize: HdsType.caption, color: c.textMuted),
                                ),
                              ),
                          ],
                        ),
                      ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ModelPainter extends CustomPainter {
  _ModelPainter({
    required this.index,
    required this.routes,
    required this.transform,
    required this.viewport,
    required this.selectedRelationship,
    required this.selectedEntities,
    required this.moving,
    required this.focus,
    required this.line,
    required this.accent,
    required this.warning,
    this.guides = const <AlignmentGuide>[],
  }) : _stamp = index.stamp,
       super(repaint: transform);

  final ModelIndex index;
  final ModelRoutes routes;
  final TransformationController transform;
  final Size viewport;
  final String? selectedRelationship;
  final Set<String> selectedEntities;

  /// Tables being dragged: only their lines are worked out anew until the
  /// drag ends.
  final Set<String> moving;
  final Set<String>? focus;
  final Color line;
  final Color accent;
  final Color warning;
  final List<AlignmentGuide> guides;
  final int _stamp;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = transform.value.getMaxScaleOnAxis();
    final visible = visibleScene(transform.value, viewport);
    final outline = DiagramDetail.at(scale) == DiagramDetail.outline;
    for (final r in index.model.relationships) {
      final selected = r.id == selectedRelationship || selectedEntities.contains(r.parent) || selectedEntities.contains(r.child);
      final faint = focus != null && !(focus!.contains(r.parent) && focus!.contains(r.child));
      final paint = Paint()
        ..color =
            (r.cardinality == 'many_to_many'
                    ? warning
                    : selected
                    ? accent
                    : line)
                .withValues(alpha: faint ? 0.15 : 1)
        ..strokeWidth = r.id == selectedRelationship ? 2.5 : 1.4
        ..style = PaintingStyle.stroke;
      if (outline) {
        final ends = straightLine(index, r);
        if (ends != null && Rect.fromPoints(ends[0], ends[1]).inflate(1).overlaps(visible)) {
          canvas.drawLine(ends[0], ends[1], paint..strokeWidth = (r.id == selectedRelationship ? 2.5 : 1) / scale);
        }
        continue;
      }
      final route = routes.line(
        index,
        r,
        visible: visible,
        keep: moving.isNotEmpty && !moving.contains(r.parent) && !moving.contains(r.child),
      );
      if (route == null || route.length < 2) {
        continue;
      }
      final path = Path()..moveTo(route.first.dx, route.first.dy);
      for (final p in route.skip(1)) {
        path.lineTo(p.dx, p.dy);
      }
      canvas.drawPath(path, paint);
      // Ends: the parent is "one" except for many-to-many; the child is
      // "many" except for one-to-one.
      _end(canvas, route[0], route[1], many: r.cardinality == 'many_to_many', paint: paint);
      _end(canvas, route[route.length - 1], route[route.length - 2], many: r.cardinality != 'one_to_one', paint: paint);
    }
    final guide = Paint()
      ..color = accent
      ..strokeWidth = 1 / math.min(1, scale);
    for (final g in guides) {
      // Dashed, 6 on and 4 off, a little past the tables it joins.
      for (var t = g.start - 12; t < g.end + 12; t += 10) {
        final a = g.vertical ? Offset(g.position, t) : Offset(t, g.position);
        final b = g.vertical ? Offset(g.position, t + 6) : Offset(t + 6, g.position);
        canvas.drawLine(a, b, guide);
      }
    }
  }

  /// Draws a crow's foot ([many]) or a bar at [tip], the point on the card
  /// edge; [towards] is the next point along the line.
  void _end(Canvas canvas, Offset tip, Offset towards, {required bool many, required Paint paint}) {
    final d = towards - tip;
    final len = d.distance;
    if (len == 0) {
      return;
    }
    final dir = d / len;
    final normal = Offset(-dir.dy, dir.dx);
    if (many) {
      final base = tip + dir * 12;
      canvas
        ..drawLine(base, tip + normal * 7, paint)
        ..drawLine(base, tip - normal * 7, paint)
        ..drawLine(base, tip, paint);
      final bar = tip + dir * 16;
      canvas.drawLine(bar + normal * 6, bar - normal * 6, paint);
    } else {
      for (final at in <double>[8, 13]) {
        final p = tip + dir * at;
        canvas.drawLine(p + normal * 6, p - normal * 6, paint);
      }
    }
  }

  @override
  bool shouldRepaint(_ModelPainter old) =>
      old._stamp != _stamp ||
      old.viewport != viewport ||
      old.selectedRelationship != selectedRelationship ||
      !setEquals(old.selectedEntities, selectedEntities) ||
      !setEquals(old.moving, moving) ||
      !setEquals(old.focus, focus) ||
      old.line != line ||
      old.accent != accent ||
      !listEquals(old.guides, guides);
}

/// Overview of the whole model with the visible area; tapping or dragging
/// moves the view.
class ModelMinimap extends StatelessWidget {
  const ModelMinimap({super.key, required this.controller, required this.transform, required this.viewport});

  final ModelerController controller;
  final TransformationController transform;
  final Size viewport;

  static const Size size = DiagramMinimap.size;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller.moves,
    builder: (BuildContext context, _) => DiagramMinimap(
      label: 'Model overview',
      boxes: controller.model == null ? const <Rect>[] : controller.index.cards.rects,
      transform: transform,
      viewport: viewport,
    ),
  );
}

/// A transform that shows all of [m] inside [viewport].
Matrix4 fitTransform(ModelDoc m, Size viewport) =>
    fitDiagram(<Rect>[for (final e in m.entities) CardMetrics.rect(e)], viewport, minScale: ModelCanvas.minScale);

/// A transform that centres [r] at the current zoom.
Matrix4 centreOn(Rect r, Size viewport, double zoom) => centreDiagramOn(r, viewport, zoom);
