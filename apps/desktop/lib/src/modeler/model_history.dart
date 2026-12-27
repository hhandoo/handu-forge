import 'dart:convert';

import 'model_doc.dart';

/// One state of a model, as the texts of its parts. States share the texts of
/// the tables and relationships that are the same in both, so a step of the
/// undo history costs no more than what it changed.
class ModelSnapshot {
  const ModelSnapshot._(this._head, this._entities, this._relationships, this._tail);

  /// The model's own fields before its tables, and those after them.
  final String _head;
  final List<String> _entities;
  final List<String> _relationships;
  final String _tail;

  /// The document, letter for letter what [ModelDoc.toJson] writes.
  String toJson() {
    final out = StringBuffer(_head.substring(0, _head.length - 1))
      ..write(',"entities":[')
      ..writeAll(_entities, ',')
      ..write('],"relationships":[')
      ..writeAll(_relationships, ',')
      ..write(']');
    if (_tail == '{}') {
      out.write('}');
    } else {
      out
        ..write(',')
        ..write(_tail.substring(1));
    }
    return out.toString();
  }

  static bool _same(List<String> a, List<String> b) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (!identical(a[i], b[i]) && a[i] != b[i]) {
        return false;
      }
    }
    return true;
  }

  bool sameAs(ModelSnapshot o) =>
      identical(this, o) ||
      (_head == o._head && _tail == o._tail && _same(_entities, o._entities) && _same(_relationships, o._relationships));

  /// Roughly the bytes that only this state holds and [next] does not.
  int _costBeside(ModelSnapshot next) {
    final shared = Set<String>.identity()
      ..addAll(next._entities)
      ..addAll(next._relationships);
    var bytes = _head.length + _tail.length + 8 * (_entities.length + _relationships.length);
    for (final t in _entities.followedBy(_relationships)) {
      if (!shared.contains(t)) {
        bytes += t.length;
      }
    }
    return bytes;
  }
}

/// The open model with its undo history.
///
/// The model is changed in place; [record] then finds out what changed. Only
/// the parts that can have changed are written out again, which matters in a
/// model of a thousand tables.
class ModelHistory {
  ModelHistory(this._doc, {this.maxSteps = 200, this.maxBytes = 64 * 1024 * 1024}) {
    _now = _read(null);
    _remember();
  }

  final int maxSteps;
  final int maxBytes;

  ModelDoc get doc => _doc;
  ModelDoc _doc;

  /// The state recorded last. The same object again after an undo, so it also
  /// tells whether something changed in between.
  ModelSnapshot get now => _now;
  late ModelSnapshot _now;

  final List<(ModelSnapshot, int)> _undo = <(ModelSnapshot, int)>[];
  final List<ModelSnapshot> _redo = <ModelSnapshot>[];
  int _undoBytes = 0;

  /// The text of each part of [doc] in [now].
  Map<Object, String> _texts = Map<Object, String>.identity();
  String? _json;

  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;

  /// The bytes the undo steps take, about.
  int get undoBytes => _undoBytes;

  /// [now] as a document, written once for each state.
  String get json => _json ??= _now.toJson();

  /// [doc] as it is. Only the parts with the ids [touches] are written again,
  /// and those that are new; all of them when it is null.
  ModelSnapshot _read(Set<String>? touches) {
    String part(Object item, String id, Map<String, Object?> Function() toMap) {
      final old = _texts[item];
      if (old != null && touches != null && !touches.contains(id)) {
        return old;
      }
      final text = jsonEncode(toMap());
      return text == old ? old! : text;
    }

    return ModelSnapshot._(
      jsonEncode(_doc.headMap()),
      <String>[for (final e in _doc.entities) part(e, e.id, e.toMap)],
      <String>[for (final r in _doc.relationships) part(r, r.id, r.toMap)],
      jsonEncode(_doc.extra),
    );
  }

  /// Remember which part of [doc] has which text of [now].
  void _remember() {
    _json = null;
    _texts = Map<Object, String>.identity();
    for (var i = 0; i < _doc.entities.length; i++) {
      _texts[_doc.entities[i]] = _now._entities[i];
    }
    for (var i = 0; i < _doc.relationships.length; i++) {
      _texts[_doc.relationships[i]] = _now._relationships[i];
    }
  }

  /// Take the changes made to [doc] as one step. [touches] names the tables
  /// and relationships that were changed; adding, removing and reordering
  /// them is always seen. Returns whether anything is different.
  bool record({Iterable<String>? touches}) {
    final next = _read(touches?.toSet());
    assert(_read(null).sameAs(next), 'a change was made to a part that "touches" does not name');
    return _step(next);
  }

  /// Another document takes the place of [doc], as one step.
  bool replace(ModelDoc doc) {
    final known = <String, String>{for (final t in _now._entities.followedBy(_now._relationships)) t: t};
    _doc = doc;
    _texts = Map<Object, String>.identity();
    final read = _read(null);
    // Parts that are as before share their text with the step before.
    List<String> shared(List<String> texts) => <String>[for (final t in texts) known[t] ?? t];
    final next = ModelSnapshot._(read._head, shared(read._entities), shared(read._relationships), read._tail);
    if (_step(next)) {
      return true;
    }
    _remember();
    return false;
  }

  bool _step(ModelSnapshot next) {
    if (next.sameAs(_now)) {
      return false;
    }
    _pushUndo(next);
    _redo.clear();
    _now = next;
    _remember();
    return true;
  }

  void _pushUndo(ModelSnapshot next) {
    final cost = _now._costBeside(next);
    _undo.add((_now, cost));
    _undoBytes += cost;
    // The last step can always be undone, however large it is.
    while (_undo.length > maxSteps || (_undoBytes > maxBytes && _undo.length > 1)) {
      _undoBytes -= _undo.removeAt(0).$2;
    }
  }

  bool undo() {
    if (_undo.isEmpty) {
      return false;
    }
    final (state, cost) = _undo.removeLast();
    _undoBytes -= cost;
    _redo.add(_now);
    _restore(state);
    return true;
  }

  bool redo() {
    if (_redo.isEmpty) {
      return false;
    }
    final next = _redo.removeLast();
    _pushUndo(next);
    _restore(next);
    return true;
  }

  void _restore(ModelSnapshot state) {
    assert(_read(null).sameAs(_now), 'the model was changed without being recorded');
    // Parts that stay as they are keep their objects.
    final kept = Map<String, List<Object>>.identity();
    _texts.forEach((Object part, String text) => (kept[text] ??= <Object>[]).add(part));
    T take<T extends Object>(String text, T Function(Map<String, Object?>) parse) {
      final same = kept[text];
      // Each object once: two parts may have the same text.
      return same != null && same.isNotEmpty ? same.removeLast() as T : parse(jsonDecode(text) as Map<String, Object?>);
    }

    _doc = ModelDoc.fromParts(
      <String, Object?>{...jsonDecode(state._head) as Map<String, Object?>, ...jsonDecode(state._tail) as Map<String, Object?>},
      <EntityDoc>[for (final t in state._entities) take(t, EntityDoc.fromMap)],
      <RelationshipDoc>[for (final t in state._relationships) take(t, RelationshipDoc.fromMap)],
    );
    _now = state;
    _remember();
  }
}
