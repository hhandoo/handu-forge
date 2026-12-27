import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/modeler/model_doc.dart';
import 'package:handu_forge/src/modeler/model_history.dart';

/// [tables] tables with [columns] columns each, and what only format 2 has.
ModelDoc model({int tables = 3, int columns = 2}) => ModelDoc.fromMap(<String, Object?>{
  'format_version': 2,
  'id': 'm',
  'name': 'Shop',
  'source': <String, Object?>{'database': 'shop'},
  'entities': <Object?>[
    for (var i = 0; i < tables; i++)
      <String, Object?>{
        'id': 'e$i',
        'name': 'table_$i',
        'columns': <Object?>[
          for (var c = 0; c < columns; c++)
            <String, Object?>{'id': 'e${i}c$c', 'name': 'column_$c', 'data_type': 'int4', 'native': 'postgres'},
        ],
        'position': <String, Object?>{'x': i * 300.0, 'y': 0.0},
        'notes': <Object?>['Index ix_$i uses an expression'],
      },
  ],
  'relationships': <Object?>[
    <String, Object?>{'id': 'r1', 'parent': 'e0', 'child': 'e1', 'cardinality': 'one_to_many', 'on_update': 'cascade'},
  ],
});

void main() {
  test('undo and redo bring back each state whole', () {
    final h = ModelHistory(model());
    final first = h.json;
    h.doc.entity('e1')!.name = 'orders';
    expect(h.record(touches: <String>['e1']), isTrue);
    final second = h.json;
    h.doc
      ..removeEntity('e0')
      ..name = 'Store';
    expect(h.record(touches: const <String>[]), isTrue, reason: 'what is removed need not be named');
    final third = h.json;
    expect(ModelDoc.fromJson(third).relationships, isEmpty);

    expect(h.undo(), isTrue);
    expect(h.json, second);
    expect(h.undo(), isTrue);
    expect(h.json, first);
    expect(h.doc.toJson(), first, reason: 'the open document is the same as its text');
    expect(h.undo(), isFalse);
    expect(h.redo(), isTrue);
    expect(h.redo(), isTrue);
    expect(h.json, third);
    expect(h.redo(), isFalse);
    // Nothing of format 2 was lost on the way.
    h
      ..undo()
      ..undo();
    expect(jsonDecode(h.json), jsonDecode(model().toJson()));
  });

  test('a change that changes nothing is no step, and an edit after undo ends redo', () {
    final h = ModelHistory(model());
    h.doc.entity('e1')!.name = 'table_1';
    expect(h.record(), isFalse);
    expect(h.canUndo, isFalse);
    h.doc.entity('e1')!.name = 'a';
    h.record();
    h.undo();
    h.doc.entity('e1')!.name = 'b';
    h.record();
    expect(h.canRedo, isFalse);
  });

  test('parts that did not change keep their objects, and the state its identity', () {
    final h = ModelHistory(model());
    final before = h.now;
    final other = h.doc.entity('e2');
    h.doc.entity('e1')!.x = 640;
    h.record(touches: <String>['e1']);
    expect(identical(h.now, before), isFalse);
    h.undo();
    expect(identical(h.now, before), isTrue);
    expect(identical(h.doc.entity('e2'), other), isTrue);
    expect(h.doc.entity('e1')!.x, 300);
  });

  test('a forgotten table is found out while testing', () {
    final h = ModelHistory(model());
    h.doc.entity('e2')!.name = 'forgotten';
    expect(() => h.record(touches: <String>['e1']), throwsAssertionError);
  });

  test('a step in a large model costs what it changed, not the whole model', () {
    final h = ModelHistory(model(tables: 1000, columns: 20));
    final whole = h.json.length;
    for (var i = 0; i < 50; i++) {
      h.doc.entity('e7')!.x += 16;
      h.record(touches: <String>['e7']);
    }
    expect(h.undoBytes, lessThan(whole), reason: '50 steps take less than one copy');
    for (var i = 0; i < 50; i++) {
      h.undo();
    }
    expect(h.doc.entity('e7')!.x, 7 * 300);
  });

  test('old steps go when there are too many or they are too large', () {
    final few = ModelHistory(model(), maxSteps: 3);
    for (var i = 0; i < 5; i++) {
      few.doc.name = 'n$i';
      few.record(touches: const <String>[]);
    }
    var steps = 0;
    while (few.undo()) {
      steps++;
    }
    expect(steps, 3);
    expect(few.doc.name, 'n1');

    final small = ModelHistory(model(), maxBytes: 1);
    small.doc.description = 'x' * 1000;
    small.record(touches: const <String>[]);
    expect(small.canUndo, isTrue, reason: 'the last step can always be undone');
  });

  test('another document in its place is one step', () {
    final h = ModelHistory(model());
    final first = h.json;
    final other = model()..entity('e0')!.name = 'customers';
    expect(h.replace(other), isTrue);
    expect(h.doc.entity('e0')!.name, 'customers');
    h.undo();
    expect(h.json, first);
    expect(h.replace(model()), isFalse, reason: 'the same content');
    h.doc.entity('e2')!.name = 'after';
    expect(h.record(touches: <String>['e2']), isTrue, reason: 'the history goes on with the new object');
  });
}
