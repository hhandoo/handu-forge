import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import 'model_doc.dart';
import 'model_index.dart';

/// Card geometry; matches `hds_modeler::layout` so engine auto layout and
/// the canvas agree on sizes.
abstract final class CardMetrics {
  static const double width = 240;
  static const double header = 36;
  static const double row = 24;
  static const double padding = 8;

  static double height(int columns) => header + row * math.max(columns, 1) + padding;

  static Rect rect(EntityDoc e) => Rect.fromLTWH(e.x, e.y, width, height(e.columns.length));

  /// Vertical centre of a column row, or of the header when [columnId] is
  /// not on the entity.
  static double rowCentre(EntityDoc e, String? columnId) {
    final i = columnId == null ? -1 : e.columns.indexWhere((ColumnDoc c) => c.id == columnId);
    return i < 0 ? e.y + header / 2 : e.y + header + row * i + row / 2;
  }
}

/// Bounds of all entity cards, or null for an empty model.
Rect? modelBounds(ModelDoc m) {
  Rect? r;
  for (final e in m.entities) {
    final c = CardMetrics.rect(e);
    r = r == null ? c : r.expandToInclude(c);
  }
  return r;
}

/// Top-left position for a new one-column card, as close to [preferred] as
/// possible without covering (or touching) an existing card.
Offset freeSpot(ModelDoc m, Offset preferred) {
  const gap = 32.0;
  final size = Size(CardMetrics.width, CardMetrics.height(1));
  final taken = <Rect>[for (final e in m.entities) CardMetrics.rect(e).inflate(gap)];
  bool free(Offset o) => !taken.any((Rect r) => r.overlaps(o & size));
  final steps = <Offset>[
    for (var i = -8; i <= 8; i++)
      for (var j = -8; j <= 8; j++) Offset(i * (CardMetrics.width + gap) / 2, j * (CardMetrics.header + CardMetrics.row * 2)),
  ]..sort((Offset a, Offset b) => a.distanceSquared.compareTo(b.distanceSquared));
  for (final s in steps) {
    if (free(preferred + s)) {
      return preferred + s;
    }
  }
  final bounds = modelBounds(m);
  return bounds == null ? preferred : Offset(bounds.right + gap * 2, bounds.top);
}

/// Room kept between a relationship line and a card it passes.
const double _clearance = 12;

/// What a line depends on: the rows it joins, its two cards, and the cards
/// that can be in its way.
class _Course {
  _Course(ModelDoc m, RelationshipDoc r, ModelIndex? index, EntityDoc parent, EntityDoc child)
    : p = CardMetrics.rect(parent),
      c = CardMetrics.rect(child),
      own = identical(parent, child),
      py = CardMetrics.rowCentre(parent, r.columns.firstOrNull?.parent),
      cy = CardMetrics.rowCentre(child, r.columns.firstOrNull?.child) {
    if (own) {
      bounds = Rect.fromLTRB(p.left, p.top, p.right + _loop, p.bottom + CardMetrics.row);
      return;
    }
    // Only cards near the two ends can be in the way.
    final near = p.expandToInclude(c).inflate(CardMetrics.width);
    final found = index == null
        ? <EntityDoc>[
            for (final e in m.entities)
              if (CardMetrics.rect(e).overlaps(near)) e,
          ]
        : <EntityDoc>[for (final i in index.cards.query(near)) m.entities[i]];
    others = <Rect>[
      for (final e in found)
        if (e.id != parent.id && e.id != child.id) CardMetrics.rect(e).inflate(_clearance),
    ];
    // A line runs along the edges of the cards it passes at most.
    bounds = others.fold(near, (Rect a, Rect b) => a.expandToInclude(b));
  }

  /// The parent's and the child's card, and the height of the line at each.
  final Rect p;
  final Rect c;
  final double py;
  final double cy;

  /// The table refers to itself.
  final bool own;
  List<Rect> others = const <Rect>[];

  /// The line is inside this, wherever it runs.
  late final Rect bounds;

  bool sameAs(_Course o) => p == o.p && c == o.c && py == o.py && cy == o.cy && own == o.own && listEquals(others, o.others);
}

const double _stub = 24;
const double _loop = _stub * 1.5;

_Course? _courseOf(ModelDoc m, RelationshipDoc r, ModelIndex? index) {
  final p = index == null ? m.entity(r.parent) : index.entity(r.parent);
  final c = index == null ? m.entity(r.child) : index.entity(r.child);
  return p == null || c == null ? null : _Course(m, r, index, p, c);
}

/// The polyline drawn for a relationship, from the parent end to the child
/// end. Lines leave and enter cards horizontally, and run around other cards
/// rather than behind them.
///
/// Each end may use the left or right edge of its card. For each choice the
/// candidates are a "Z" with one vertical channel, and a detour with one
/// horizontal channel; channels are tried in the gap between the cards and
/// beside every card near the line. The shortest candidate that crosses no
/// card wins, with a cost per bend so simple lines are preferred. When every
/// candidate crosses a card, the one crossing fewest is used.
List<Offset> relationshipRoute(ModelDoc m, RelationshipDoc r, {ModelIndex? index}) {
  final course = _courseOf(m, r, index);
  return course == null ? const <Offset>[] : _route(course);
}

List<Offset> _route(_Course course) {
  final _Course(p: pr, c: cr, :py, :cy, :others) = course;
  if (course.own) {
    final x = pr.right + _loop;
    return <Offset>[Offset(pr.right, py), Offset(x, py), Offset(x, cy + CardMetrics.row), Offset(pr.right, cy + CardMetrics.row)];
  }
  // The line may touch its own cards only where it leaves and enters them.
  final own = <Rect>[pr.deflate(1), cr.deflate(1)];

  List<Offset> best = const <Offset>[];
  var bestCost = double.infinity;
  void consider(List<Offset> points) {
    final route = _simplify(points);
    var cost = (route.length - 2) * 24.0;
    for (var i = 0; i + 1 < route.length && cost < bestCost; i++) {
      final seg = Rect.fromPoints(route[i], route[i + 1]);
      cost += (route[i + 1] - route[i]).distance;
      for (final o in others) {
        if (seg.overlaps(o)) {
          cost += 100000;
        }
      }
      for (final o in own) {
        if (seg.overlaps(o)) {
          cost += 100000;
        }
      }
    }
    if (cost < bestCost) {
      bestCost = cost;
      best = route;
    }
  }

  final channelsX = <double>{
    for (final o in others) ...<double>[o.left, o.right],
  };
  final channelsY = <double>{
    py,
    cy,
    pr.top - _clearance,
    pr.bottom + _clearance,
    cr.top - _clearance,
    cr.bottom + _clearance,
    for (final o in others) ...<double>[o.top, o.bottom],
  };
  for (final parentRight in <bool>[true, false]) {
    for (final childRight in <bool>[false, true]) {
      final s = Offset(parentRight ? pr.right : pr.left, py);
      final s1 = Offset(s.dx + (parentRight ? _stub : -_stub), py);
      final e = Offset(childRight ? cr.right : cr.left, cy);
      final e1 = Offset(e.dx + (childRight ? _stub : -_stub), cy);
      bool fits(double x) => (parentRight ? x >= s1.dx : x <= s1.dx) && (childRight ? x >= e1.dx : x <= e1.dx);
      for (final x in <double>{(s1.dx + e1.dx) / 2, s1.dx, e1.dx, ...channelsX}) {
        if (fits(x)) {
          consider(<Offset>[s, Offset(x, py), Offset(x, cy), e]);
        }
      }
      for (final y in channelsY) {
        consider(<Offset>[s, s1, Offset(s1.dx, y), Offset(e1.dx, y), e1, e]);
      }
    }
  }
  return best;
}

/// Drops repeated points and points in the middle of a straight run.
List<Offset> _simplify(List<Offset> points) {
  final out = <Offset>[];
  for (final p in points) {
    if (out.isNotEmpty && out.last == p) {
      continue;
    }
    if (out.length >= 2) {
      final a = out[out.length - 2];
      final b = out.last;
      if ((a.dx == b.dx && b.dx == p.dx) || (a.dy == b.dy && b.dy == p.dy)) {
        out.removeLast();
      }
    }
    out.add(p);
  }
  return out;
}

double _distanceToSegment(Offset p, Offset a, Offset b) {
  final ab = b - a;
  final len2 = ab.dx * ab.dx + ab.dy * ab.dy;
  if (len2 == 0) {
    return (p - a).distance;
  }
  final t = (((p - a).dx * ab.dx + (p - a).dy * ab.dy) / len2).clamp(0.0, 1.0);
  return (p - (a + ab * t)).distance;
}

/// Whether a line passes within [tolerance] of [point].
bool _passes(List<Offset> route, Offset point, double tolerance) {
  for (var i = 0; i + 1 < route.length; i++) {
    if (_distanceToSegment(point, route[i], route[i + 1]) <= tolerance) {
      return true;
    }
  }
  return false;
}

/// The relationship whose line passes within [tolerance] of [point].
String? relationshipAt(ModelDoc m, Offset point, {double tolerance = 6}) => ModelRoutes().at(ModelIndex(m), point, tolerance: tolerance);

class _Drawn {
  _Drawn(this.course, this.stamp);

  _Course course;

  /// The state of the index that [course] was checked for.
  int stamp;
  List<Offset>? _points;
  List<Offset> get points => _points ??= _route(course);
}

/// The lines of the open model. A line is worked out when it is first seen,
/// and again only when its own cards or those in its way have changed.
class ModelRoutes {
  final Expando<_Drawn> _lines = Expando<_Drawn>();

  /// How many lines were worked out, for tests.
  int worked = 0;

  /// The line of [r], or null when it is outside [visible] or has no ends.
  /// With [keep] it stays as it was drawn last, although cards have moved.
  List<Offset>? line(ModelIndex index, RelationshipDoc r, {Rect? visible, bool keep = false}) {
    var drawn = _lines[r];
    if (drawn == null || (drawn.stamp != index.stamp && !keep)) {
      final course = _courseOf(index.model, r, index);
      if (course == null) {
        return null;
      }
      if (drawn != null && drawn.course.sameAs(course)) {
        drawn.stamp = index.stamp;
      } else {
        _lines[r] = drawn = _Drawn(course, index.stamp);
      }
    }
    if (visible != null && !drawn.course.bounds.overlaps(visible)) {
      return null;
    }
    if (drawn._points == null) {
      worked++;
    }
    return drawn.points;
  }

  /// The topmost line within [tolerance] of [point]. [straight] when the lines
  /// are drawn from card to card ([straightLine]).
  String? at(ModelIndex index, Offset point, {double tolerance = 6, bool straight = false}) {
    final near = Rect.fromCircle(center: point, radius: tolerance);
    for (final r in index.model.relationships.reversed) {
      final points = straight ? straightLine(index, r) : line(index, r, visible: near);
      if (points != null && _passes(points, point, tolerance)) {
        return r.id;
      }
    }
    return null;
  }
}

/// The line between the middles of two cards, for a view from far away.
List<Offset>? straightLine(ModelIndex index, RelationshipDoc r) {
  final p = index.numberOf(r.parent);
  final c = index.numberOf(r.child);
  return p == null || c == null ? null : <Offset>[index.cards[p].center, index.cards[c].center];
}
