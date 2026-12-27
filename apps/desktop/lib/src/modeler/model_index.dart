import 'package:design_system/design_system.dart';
import 'package:flutter/painting.dart';

import '../engine/engine.dart';
import 'model_doc.dart';
import 'model_routes.dart';

/// Finds the parts of a model without looking through all of them. It is made
/// for one state of the model and made anew after an edit; only moved cards
/// are followed ([moved]).
class ModelIndex {
  ModelIndex(this.model) : cards = DiagramIndex(<Rect>[for (final e in model.entities) CardMetrics.rect(e)]) {
    for (final (i, e) in model.entities.indexed) {
      _entities.putIfAbsent(e.id, () => i);
    }
    for (final r in model.relationships) {
      _relationships.putIfAbsent(r.id, () => r);
      (_of[r.parent] ??= <RelationshipDoc>[]).add(r);
      if (r.child != r.parent) {
        (_of[r.child] ??= <RelationshipDoc>[]).add(r);
      }
      (_foreignKeys[r.child] ??= <String>{}).addAll(r.columns.map((ColumnPairDoc p) => p.child));
    }
  }

  final ModelDoc model;

  /// The cards by the number of their table in [ModelDoc.entities].
  final DiagramIndex cards;
  final Map<String, int> _entities = <String, int>{};
  final Map<String, RelationshipDoc> _relationships = <String, RelationshipDoc>{};
  final Map<String, List<RelationshipDoc>> _of = <String, List<RelationshipDoc>>{};
  final Map<String, Set<String>> _foreignKeys = <String, Set<String>>{};

  static int _stamps = 0;

  /// Different after every edit and move, for what is kept beside the index.
  int get stamp => _stamp;
  int _stamp = ++_stamps;

  int? numberOf(String entityId) => _entities[entityId];

  EntityDoc? entity(String id) {
    final i = _entities[id];
    return i == null ? null : model.entities[i];
  }

  RelationshipDoc? relationship(String id) => _relationships[id];

  /// The relationships a table is an end of.
  List<RelationshipDoc> relationshipsOf(String entityId) => _of[entityId] ?? const <RelationshipDoc>[];

  /// Ids of the table's columns that refer to another table.
  Set<String> foreignKeysOf(String entityId) => _foreignKeys[entityId] ?? const <String>{};

  /// The table [entityId] has another place.
  void moved(String entityId) {
    if (_entities[entityId] case final int i) {
      cards.move(i, CardMetrics.rect(model.entities[i]));
      _stamp = ++_stamps;
    }
  }

  /// The tables that can be reached from [ids] over at most [steps]
  /// relationships, themselves included.
  Set<String> related(Iterable<String> ids, int steps) {
    final found = ids.toSet();
    var edge = found.toList();
    for (var s = 0; s < steps && edge.isNotEmpty; s++) {
      edge = <String>[
        for (final id in edge)
          for (final r in relationshipsOf(id))
            for (final other in <String>[r.parent, r.child])
              if (_entities.containsKey(other) && found.add(other)) other,
      ];
    }
    return found;
  }
}

/// How many issues a table has, and whether one of them is an error.
typedef EntityIssues = ({int count, bool error});

Map<String, EntityIssues> issuesByEntity(List<ModelIssueDto> issues) {
  final out = <String, EntityIssues>{};
  for (final i in issues) {
    if (i.entityId case final String id) {
      final had = out[id];
      out[id] = (count: (had?.count ?? 0) + 1, error: (had?.error ?? false) || i.severity == 'error');
    }
  }
  return out;
}
