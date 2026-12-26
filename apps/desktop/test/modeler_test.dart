import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/layout_prefs.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/modeler/alignment.dart';
import 'package:handu_forge/src/modeler/model_canvas.dart';
import 'package:handu_forge/src/modeler/model_doc.dart';
import 'package:handu_forge/src/modeler/modeler_controller.dart';
import 'package:handu_forge/src/platform/file_dialogs.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:material_ui/material_ui.dart';

import 'connections_test.dart' show request;
import 'fake_engine.dart';

class _RefusingImports extends FakeEngine {
  @override
  Future<String> importModelFile(String path) async => throw Exception('not a data model');
}

/// Refuses or holds saves, and refuses the analysis calls, on demand.
class _TroubledEngine extends FakeEngine {
  String? saveFailure;
  bool refuse = false;

  /// The saves that wait, in the order they came, when [hold] is set.
  bool hold = false;
  final List<Completer<void>> held = <Completer<void>>[];
  Completer<void>? loadGate;

  /// Holds the answer to opening a project, which is open by then.
  Completer<void>? openGate;

  /// The project each save went into, with the model.
  final List<(String, String)> savedIn = <(String, String)>[];

  /// What the file held when it was deleted: the copy in the history.
  String? deleted;

  @override
  Future<String> loadModel(String id) async {
    final json = await super.loadModel(id);
    await loadGate?.future;
    return json;
  }

  @override
  Future<ProjectSummary> openProject(String path) async {
    if (path.startsWith('/nowhere')) {
      await openGate?.future;
      throw Exception('there is no project at $path');
    }
    final p = await super.openProject(path);
    await openGate?.future;
    return p;
  }

  @override
  Future<void> saveModel(String modelJson) async {
    if (saveFailure case final why?) {
      throw Exception(why);
    }
    if (hold) {
      final gate = Completer<void>();
      held.add(gate);
      await gate.future;
    }
    savedIn.add((project!.path, modelJson));
    await super.saveModel(modelJson);
  }

  @override
  Future<void> deleteModel(String id) async {
    if (refuse) {
      throw Exception('the folder is read-only');
    }
    deleted = modelFiles[id];
    await super.deleteModel(id);
  }

  @override
  Future<List<ModelVersionDto>> listModelVersions(String id) async =>
      refuse ? throw Exception('the history cannot be read') : super.listModelVersions(id);

  @override
  Future<List<RelationshipSuggestionDto>> suggestModelRelationships(String modelJson) async =>
      refuse ? throw Exception('no answer') : super.suggestModelRelationships(modelJson);

  @override
  Future<MigrationPlanDto> diffModelWithConnection(
    String modelJson,
    String connectionId,
    String database,
    String? schema, {
    bool dropMissingTables = false,
  }) async => refuse
      ? throw Exception('the connection was lost')
      : super.diffModelWithConnection(modelJson, connectionId, database, schema, dropMissingTables: dropMissingTables);
}

class _PickedFile extends FileDialogs {
  const _PickedFile(this.path);

  final String path;

  @override
  Future<String?> openLocation({required String label, List<String> extensions = const <String>[]}) async => path;
}

/// Lists one version saved at [stamp], as the engine writes it (RFC 3339, UTC).
class _StampedVersions extends FakeEngine {
  _StampedVersions(this.stamp);

  final String stamp;

  @override
  Future<List<ModelVersionDto>> listModelVersions(String id) async => <ModelVersionDto>[
    ModelVersionDto(path: '$id#0', label: 'before cleanup', savedAt: stamp),
  ];
}

Future<AppScope> pumpModeler(
  WidgetTester tester,
  FakeEngine engine, {
  bool project = true,
  Size size = const Size(1600, 1000),
  FileDialogs dialogs = const FileDialogs(),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(HanduForgeApp(engine: engine, dialogs: dialogs, checkUpdatesOnLaunch: false, healthCheckInterval: null));
  await tester.pumpAndSettle();
  final scope = AppScope.of(tester.element(find.byType(Shell)));
  if (project) {
    await scope.app.createProject('/home/projects', 'Demo');
  }
  scope.app.setWorkspace(Workspace.modeler);
  await tester.pumpAndSettle();
  return scope;
}

/// A model with customers (id) and orders (id, customer_id) and no
/// relationship yet.
String shopJson({String id = 'm1'}) => jsonEncode(<String, Object?>{
  'format_version': 1,
  'id': id,
  'name': 'Shop',
  'description': '',
  'kind': 'physical',
  'dialect': 'sqlite',
  'entities': <Object?>[
    <String, Object?>{
      'id': 'e1',
      'name': 'customers',
      'columns': <Object?>[
        <String, Object?>{'id': 'e1c1', 'name': 'id', 'data_type': 'integer', 'nullable': false, 'primary_key': true},
        <String, Object?>{'id': 'e1c2', 'name': 'name', 'data_type': 'text'},
      ],
      'position': <String, Object?>{'x': 32.0, 'y': 32.0},
    },
    <String, Object?>{
      'id': 'e2',
      'name': 'orders',
      'columns': <Object?>[
        <String, Object?>{'id': 'e2c1', 'name': 'id', 'data_type': 'integer', 'nullable': false, 'primary_key': true},
        <String, Object?>{'id': 'e2c2', 'name': 'total', 'data_type': 'decimal(18,2)'},
      ],
      'position': <String, Object?>{'x': 400.0, 'y': 32.0},
    },
  ],
  'relationships': <Object?>[],
});

/// Let pending saves and checks run.

/// A model of cards at the given positions, each with [columns] columns
/// named `<id>c1`, `<id>c2`…
ModelDoc layoutDoc(Map<String, Offset> cards, {int columns = 3}) {
  final doc = ModelDoc.fromJson(shopJson())
    ..entities.clear()
    ..relationships.clear();
  cards.forEach((String id, Offset at) {
    doc.entities.add(
      EntityDoc(
        id: id,
        name: id,
        x: at.dx,
        y: at.dy,
        columns: <ColumnDoc>[for (var i = 1; i <= columns; i++) ColumnDoc(id: '${id}c$i', name: 'c$i', dataType: 'integer')],
      ),
    );
  });
  return doc;
}

RelationshipDoc relate(ModelDoc doc, String id, String parent, String child, {int parentRow = 1, int childRow = 2}) {
  final r = RelationshipDoc(
    id: id,
    parent: parent,
    child: child,
    columns: <ColumnPairDoc>[ColumnPairDoc(parent: '${parent}c$parentRow', child: '${child}c$childRow')],
  );
  doc.relationships.add(r);
  return r;
}

/// Cards (other than the line's own) that a route passes through.
List<String> crossedBy(ModelDoc doc, RelationshipDoc r, List<Offset> route) => <String>[
  for (final e in doc.entities)
    for (var i = 0; i + 1 < route.length; i++)
      if (Rect.fromPoints(
        route[i],
        route[i + 1],
      ).overlaps(e.id == r.parent || e.id == r.child ? CardMetrics.rect(e).deflate(1) : CardMetrics.rect(e)))
        e.id,
];

Future<void> settleTimers(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 1));
  await tester.pumpAndSettle();
}

void main() {
  group('ModelDoc', () {
    test('round-trips the engine format and keeps every field', () {
      final doc = ModelDoc.fromJson(shopJson());
      doc.entities[0].columns[1]
        ..defaultValue = "'anonymous'"
        ..expression = null
        ..unique = true;
      doc.relationships.add(
        RelationshipDoc(
          id: 'r1',
          parent: 'e1',
          child: 'e2',
          onDelete: 'cascade',
          columns: <ColumnPairDoc>[ColumnPairDoc(parent: 'e1c1', child: 'e2c2')],
        ),
      );
      final again = ModelDoc.fromJson(doc.toJson());
      expect(again.toJson(), doc.toJson());
      final map = jsonDecode(doc.toJson()) as Map<String, Object?>;
      final rel = (map['relationships']! as List<Object?>).first! as Map<String, Object?>;
      expect(rel['on_delete'], 'cascade');
      expect(rel['cardinality'], 'one_to_many');
      final col = ((map['entities']! as List<Object?>).first! as Map<String, Object?>)['columns']! as List<Object?>;
      expect((col[1]! as Map<String, Object?>)['default_value'], "'anonymous'");
    });

    test('missing optional fields take the engine defaults', () {
      final doc = ModelDoc.fromJson(
        '{"format_version":1,"id":"m","name":"n","entities":[{"id":"e1","name":"t","columns":[{"id":"c","name":"a","data_type":"int"}]}]}',
      );
      expect(doc.dialect, 'sqlite');
      expect(doc.kind, 'physical');
      expect(doc.entities.single.columns.single.nullable, isTrue);
      expect(doc.entities.single.role, 'table');
      expect(() => ModelDoc.fromJson('[]'), throwsFormatException);
    });

    test('removing an entity removes its relationships; ids stay unique', () {
      final doc = ModelDoc.fromJson(shopJson())..relationships.add(RelationshipDoc(id: 'r9', parent: 'e1', child: 'e2'));
      expect(doc.freshId('e'), isNot(anyOf('e1', 'e2')));
      expect(doc.freshEntityName('customers'), 'customers_2');
      doc.removeEntity('e1');
      expect(doc.relationships, isEmpty);
    });

    test('relationship lines run around cards in the way', () {
      // A card sits on the straight line between parent and child.
      final doc = layoutDoc(<String, Offset>{'p': Offset.zero, 'block': const Offset(400, 0), 'c': const Offset(800, 0)});
      final r = relate(doc, 'r', 'p', 'c');
      final route = relationshipRoute(doc, r);
      expect(crossedBy(doc, r, route), isEmpty);
      expect(route.first, Offset(CardMetrics.width, CardMetrics.rowCentre(doc.entity('p')!, 'pc1')));
      expect(route.last, Offset(800, CardMetrics.rowCentre(doc.entity('c')!, 'cc2')));

      // The layout seen after Auto layout: a parent in the first column, its
      // child in the third, and two cards stacked in the middle column.
      final shop = layoutDoc(<String, Offset>{
        'customers': const Offset(0, 0),
        'products': const Offset(0, 240),
        'orders': const Offset(420, 0),
        'reviews': const Offset(420, 220),
        'items': const Offset(840, 0),
      }, columns: 4);
      final items = relate(shop, 'r', 'products', 'items');
      expect(crossedBy(shop, items, relationshipRoute(shop, items)), isEmpty, reason: 'products → items avoids orders and reviews');
      // Unobstructed lines stay simple: three segments at most.
      final direct = relate(shop, 'd', 'orders', 'items');
      expect(relationshipRoute(shop, direct).length, lessThanOrEqualTo(4));
    });

    test('routes leave and enter cards horizontally on random layouts', () {
      final rnd = math.Random(7);
      for (var round = 0; round < 40; round++) {
        final cards = <String, Offset>{for (var i = 0; i < 8; i++) 'e$i': Offset(rnd.nextInt(12) * 160.0, rnd.nextInt(8) * 180.0)};
        final doc = layoutDoc(cards);
        for (var i = 0; i < 8; i++) {
          final r = relate(doc, 'r$i', 'e${rnd.nextInt(8)}', 'e${rnd.nextInt(8)}');
          final route = relationshipRoute(doc, r);
          expect(route.length, greaterThanOrEqualTo(2));
          for (var k = 0; k + 1 < route.length; k++) {
            final d = route[k + 1] - route[k];
            expect(d.dx == 0 || d.dy == 0, isTrue, reason: 'segments are horizontal or vertical');
          }
          expect(route[1].dy, route[0].dy, reason: 'leaves the parent horizontally');
          expect(route[route.length - 2].dy, route.last.dy, reason: 'enters the child horizontally');
          final pr = CardMetrics.rect(doc.entity(r.parent)!);
          expect(route.first.dx == pr.left || route.first.dx == pr.right, isTrue);
        }
      }
    });

    test('routing 500 tables and 500 relationships stays fast', () {
      final rnd = math.Random(3);
      final doc = layoutDoc(<String, Offset>{for (var i = 0; i < 500; i++) 'e$i': Offset((i % 25) * 320.0, (i ~/ 25) * 200.0)});
      for (var i = 0; i < 500; i++) {
        relate(doc, 'r$i', 'e${rnd.nextInt(500)}', 'e${rnd.nextInt(500)}');
      }
      final watch = Stopwatch()..start();
      for (final r in doc.relationships) {
        relationshipRoute(doc, r);
      }
      watch.stop();
      // ignore: avoid_print
      print('routed 500 relationships among 500 tables in ${watch.elapsedMilliseconds} ms');
      expect(watch.elapsedMilliseconds, lessThan(5000), reason: 'a guard against runaway cost, not a benchmark');
    });

    test('relationship lines are found near their route', () {
      final doc = ModelDoc.fromJson(shopJson())
        ..relationships.add(
          RelationshipDoc(
            id: 'r1',
            parent: 'e1',
            child: 'e2',
            columns: <ColumnPairDoc>[ColumnPairDoc(parent: 'e1c1', child: 'e2c2')],
          ),
        );
      final route = relationshipRoute(doc, doc.relationships.single);
      expect(route.first.dx, 32 + CardMetrics.width, reason: 'leaves the parent on its right edge');
      expect(route.last.dx, 400, reason: 'enters the child on its left edge');
      final mid = Offset((route[1].dx + route[2].dx) / 2, (route[1].dy + route[2].dy) / 2);
      expect(relationshipAt(doc, mid), 'r1');
      expect(relationshipAt(doc, const Offset(5, 5)), isNull);
    });
  });

  group('ModelerController', () {
    test('new tables are placed where they cover no other table', () {
      final doc = ModelDoc.fromJson(shopJson());
      expect(doc.entities, isNotEmpty);
      for (final e in doc.entities) {
        final at = freeSpot(doc, Offset(e.x + 10, e.y + 10));
        final rect = at & Size(CardMetrics.width, CardMetrics.height(1));
        expect(doc.entities.any((EntityDoc o) => CardMetrics.rect(o).overlaps(rect)), isFalse, reason: 'placed over ${e.name}');
        expect((at - Offset(e.x, e.y)).distance, lessThan(800), reason: 'it stays near the requested spot');
      }
      final empty = ModelDoc.fromJson(shopJson())..entities.clear();
      expect(freeSpot(empty, const Offset(40, 40)), const Offset(40, 40));
    });

    test('singular names for foreign keys', () {
      expect(ModelerController.singular('customers'), 'customer');
      expect(ModelerController.singular('categories'), 'category');
      expect(ModelerController.singular('addresses'), 'address');
      expect(ModelerController.singular('status'), 'status');
      expect(ModelerController.singular('person'), 'person');
    });

    test('foreign key names match those the engine makes (suggest.rs singular)', () {
      const same = <String, String>{
        'boxes': 'box',
        'matches': 'match',
        'dishes': 'dish',
        'classes': 'class',
        'cases': 'case',
        'purchases': 'purchase',
        'class': 'class',
        'Customers': 'customer',
        'OrderLines': 'orderline',
      };
      same.forEach((String table, String key) => expect(ModelerController.singular(table), key, reason: table));
    });
  });

  testWidgets('without a project the modeler asks for one', (WidgetTester tester) async {
    await pumpModeler(tester, FakeEngine(), project: false);
    expect(find.text('Data models are kept in a project'), findsOneWidget);
    expect(find.text('New project'), findsWidgets);
  });

  testWidgets('create a model, add tables and a relationship; undo, redo and autosave', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpModeler(tester, engine);
    expect(find.text('No data models yet'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('new-model')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey<String>('new-model-name')), 'Shop');
    await tester.tap(find.text('Create model'));
    await tester.pumpAndSettle();
    expect(engine.calls, contains('createModel:Shop:sqlite'));
    final ctl = scope.modeler;
    expect(ctl.model?.name, 'Shop');

    await tester.tap(find.byTooltip('Add table'));
    await tester.pumpAndSettle();
    final first = ctl.model!.entities.single;
    expect(first.primaryKey.single.name, 'id');
    expect(ctl.selectedEntity?.id, first.id, reason: 'a new table is selected for editing');

    // Rename in the inspector: applied on Enter, as one undo step.
    final original = first.name;
    await tester.enterText(find.byKey(ValueKey<String>('entity-name-${first.id}')), 'customers');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(ctl.model!.entities.single.name, 'customers');
    expect(find.text('customers'), findsWidgets);
    // Enter commits and the field then loses focus; that must not record a second step.
    await tester.tap(find.byTooltip('Undo'));
    await tester.pumpAndSettle();
    expect(ctl.model!.entities.single.name, original);
    await tester.tap(find.byTooltip('Redo'));
    await tester.pumpAndSettle();
    expect(ctl.model!.entities.single.name, 'customers');

    final second = ctl.addEntity(const Offset(480, 64))!;
    ctl.edit((ModelDoc m) => m.entity(second)!.name = 'orders');
    final rel = ctl.addRelationship(first.id, second, 'one_to_many', onDelete: 'cascade')!;
    await tester.pumpAndSettle();
    final orders = ctl.model!.entity(second)!;
    final fk = orders.columns.singleWhere((ColumnDoc c) => c.name == 'customer_id');
    expect(fk.dataType, 'integer');
    expect(ctl.model!.relationship(rel)!.columns.single.child, fk.id);
    expect(find.text('Relationship'), findsOneWidget, reason: 'the new relationship is shown in the inspector');

    ctl.undo();
    await tester.pumpAndSettle();
    expect(ctl.model!.relationships, isEmpty);
    expect(ctl.model!.entity(second)!.columns.where((ColumnDoc c) => c.name == 'customer_id'), isEmpty);
    ctl.redo();
    await tester.pumpAndSettle();
    expect(ctl.model!.relationships, hasLength(1));

    await settleTimers(tester);
    expect(engine.calls, contains('saveModel'));
    final saved = ModelDoc.fromJson(engine.modelFiles[ctl.model!.id]!);
    expect(saved.entities.map((EntityDoc e) => e.name), <String>['customers', 'orders']);
    expect(saved.relationships.single.onDelete, 'cascade');
    expect(find.textContaining('Saved'), findsOneWidget);
  });

  testWidgets('dragging a table is one undo step and snaps to the grid', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    await tester.pumpAndSettle();
    final ctl = scope.modeler;
    final before = ctl.model!.entity('e1')!;
    final (x0, y0) = (before.x, before.y);

    await tester.drag(find.text('customers'), const Offset(70, 45));
    await tester.pumpAndSettle();
    final after = ctl.model!.entity('e1')!;
    expect(after.x, isNot(x0));
    expect(after.x % ModelerController.grid, 0);
    expect(after.y % ModelerController.grid, 0);
    expect(ctl.canUndo, isTrue);

    ctl.undo();
    await tester.pumpAndSettle();
    expect((ctl.model!.entity('e1')!.x, ctl.model!.entity('e1')!.y), (x0, y0));
    expect(ctl.canUndo, isFalse, reason: 'the whole drag was a single step');
  });

  testWidgets('the inspector is resizable and its width is remembered', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    await tester.pumpAndSettle();
    final handle = find.byWidgetPredicate((Widget w) => w is MouseRegion && w.cursor == SystemMouseCursors.resizeColumn).last;
    final x0 = tester.getCenter(handle).dx;
    // The inspector is on the right: dragging the divider left widens it.
    await tester.drag(handle, const Offset(-90, 0));
    await tester.pumpAndSettle();
    final saved = LayoutPrefs.fromJson(engine.layout).modelerInspectorWidth;
    expect(saved, greaterThan(LayoutPrefs.defaultModelerInspectorWidth + 40));
    expect(x0 - tester.getCenter(handle).dx, moreOrLessEquals(saved - LayoutPrefs.defaultModelerInspectorWidth));
  });

  testWidgets('dragging near another table lines it up, shows a guide, and keeps the alignment', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    await tester.pumpAndSettle();
    final ctl = scope.modeler;
    final customers = ctl.model!.entity('e1')!;
    final orders = ctl.model!.entity('e2')!;
    // Put orders well below customers, 5 px to the right of its left edge.
    orders
      ..x = customers.x + 5
      ..y = customers.y + 400;
    ctl.beginDrag('e2');
    ctl.dragBy(const Offset(0, 3));
    expect(orders.x, customers.x, reason: 'pulled into line with customers');
    expect(ctl.guides.where((AlignmentGuide g) => g.vertical && g.position == customers.x), isNotEmpty);
    ctl.endDrag();
    expect(ctl.guides, isEmpty);
    expect(orders.x, customers.x, reason: 'the aligned axis is not snapped away');
    expect(orders.y % ModelerController.grid, 0, reason: 'the other axis snaps to the grid');
    expect(ctl.canUndo, isTrue);
  });

  testWidgets('shift-click selects several tables and Delete removes them', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    await tester.pumpAndSettle();
    final ctl = scope.modeler;

    await tester.tap(find.text('customers'));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.tap(find.text('orders'));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
    expect(ctl.selectedEntities, <String>{'e1', 'e2'});
    expect(find.text('2 tables'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pumpAndSettle();
    expect(ctl.model!.entities, isEmpty);
    ctl.undo();
    await tester.pumpAndSettle();
    expect(ctl.model!.entities, hasLength(2));
  });

  testWidgets('issues are listed, block DDL, and DDL is shown when they are fixed', (WidgetTester tester) async {
    final engine = FakeEngine()
      ..modelIssues = const <ModelIssueDto>[
        ModelIssueDto(
          severity: 'error',
          code: 'invalid_type',
          message: 'orders.total has an invalid type',
          entityId: 'e2',
          columnId: 'e2c2',
        ),
        ModelIssueDto(severity: 'warning', code: 'no_primary_key', message: 'customers has no primary key', entityId: 'e1'),
      ];
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    await tester.pumpAndSettle();
    expect(find.text('1 error, 1 warning'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('issues-toggle')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('orders.total has an invalid type'));
    await tester.pumpAndSettle();
    expect(scope.modeler.selectedEntities, <String>{'e2'}, reason: 'an issue selects what it is about');

    await tester.tap(find.byTooltip('Generate DDL'));
    await tester.pumpAndSettle();
    expect(find.text('DDL cannot be generated yet'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('ddl-text')), findsNothing);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();

    engine.modelIssues = const <ModelIssueDto>[];
    await tester.tap(find.byTooltip('Generate DDL'));
    await tester.pumpAndSettle();
    expect(find.textContaining('CREATE TABLE "customers"'), findsOneWidget);
  });

  testWidgets('applying DDL needs a writable connection and confirmation', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    final profile = await scope.connections.save(request('Warehouse', password: 'secret'));
    await scope.connections.connect(profile!.id);
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Generate DDL'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('apply-ddl')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('target-connection')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Warehouse').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Run DDL on Warehouse?'), findsOneWidget);
    expect(engine.executed, isEmpty, reason: 'nothing runs before confirmation');

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(engine.executed, isEmpty);

    await tester.tap(find.byKey(const ValueKey<String>('apply-ddl')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('target-connection')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Warehouse').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Run DDL'));
    await tester.pumpAndSettle();
    expect(engine.executed.single.$1, profile.id);
    expect(engine.executed.single.$2, 'app');
    expect(engine.executed.single.$3, contains('CREATE TABLE "orders"'));
  });

  testWidgets('comparing with a database shows the plan, flags data loss and runs only after confirmation', (WidgetTester tester) async {
    final engine = FakeEngine()
      ..migrationPlan = const MigrationPlanDto(
        steps: <MigrationStepDto>[
          MigrationStepDto(sql: 'ALTER TABLE "orders" ADD COLUMN "note" TEXT;', summary: 'Add column orders.note', destructive: false),
          MigrationStepDto(
            sql: 'ALTER TABLE "customers" DROP COLUMN "legacy";',
            summary: 'Drop column customers.legacy',
            destructive: true,
          ),
        ],
        manual: <String>['table audit is not in the model and is left as it is'],
        script: '-- script',
        issues: <ModelIssueDto>[],
        untested: true,
      );
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    final profile = await scope.connections.save(request('Warehouse', password: 'secret'));
    await scope.connections.connect(profile!.id);
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Compare with database'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('target-connection')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Warehouse').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Compare'));
    await tester.pumpAndSettle();
    expect(engine.calls.where((String c) => c.startsWith('diffModel:${profile.id}:app')), hasLength(1));
    expect(find.text('Changes to the database'), findsOneWidget);
    expect(find.text('Add column orders.note'), findsOneWidget);
    expect(find.text('May lose data'), findsOneWidget, reason: 'only the drop is flagged');
    expect(find.textContaining('have not been tested against a server'), findsOneWidget);
    expect(find.text('table audit is not in the model and is left as it is'), findsOneWidget);

    // Asking to drop missing tables compares again with that option.
    await tester.tap(find.byKey(const ValueKey<String>('migration-drop-tables')));
    await tester.pumpAndSettle();
    expect(engine.calls.last, endsWith(':drop=true'));

    await tester.tap(find.byKey(const ValueKey<String>('apply-migration')));
    await tester.pumpAndSettle();
    expect(find.text('Run, including 1 that may lose data'), findsOneWidget);
    expect(engine.executed, isEmpty, reason: 'nothing runs before confirmation');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(engine.executed, isEmpty);

    await tester.tap(find.byKey(const ValueKey<String>('apply-migration')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Run, including 1 that may lose data'));
    await tester.pumpAndSettle();
    expect(engine.executed.single.$1, profile.id);
    expect(engine.executed.single.$3, 'ALTER TABLE "orders" ADD COLUMN "note" TEXT;\nALTER TABLE "customers" DROP COLUMN "legacy";');
    expect(find.text('Changes to the database'), findsNothing, reason: 'the dialog closes after a successful run');
  });

  testWidgets('a matching database and a model with errors are reported, with nothing to apply', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    final profile = await scope.connections.save(request('Warehouse', password: 'secret'));
    await scope.connections.connect(profile!.id);
    await tester.pumpAndSettle();
    Future<void> compare() async {
      await tester.tap(find.byTooltip('Compare with database'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('target-connection')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Warehouse').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Compare'));
      await tester.pumpAndSettle();
    }

    await compare();
    expect(find.text('The database matches the model'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('apply-migration')), findsNothing);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();

    engine.migrationPlan = const MigrationPlanDto(
      steps: <MigrationStepDto>[],
      manual: <String>[],
      script: '',
      issues: <ModelIssueDto>[ModelIssueDto(severity: 'error', code: 'invalid_type', message: 'orders.total has an invalid type')],
      untested: false,
    );
    await compare();
    expect(find.text('Fix the model first'), findsOneWidget);
    expect(find.text('orders.total has an invalid type'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('apply-migration')), findsNothing);
  });

  testWidgets('suggested relationships are only added when accepted', (WidgetTester tester) async {
    final engine = FakeEngine()
      ..modelSuggestions = const <RelationshipSuggestionDto>[
        RelationshipSuggestionDto(
          parentId: 'e1',
          childId: 'e2',
          columns: <ColumnPairDto>[ColumnPairDto(parent: 'e1c1', child: 'e2c2')],
          cardinality: 'one_to_many',
          childOptional: true,
          confidence: 'high',
          evidence: <String>['test suggestion'],
        ),
      ];
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Suggest relationships'));
    await tester.pumpAndSettle();
    expect(find.text('test suggestion'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(scope.modeler.model!.relationships, isEmpty);

    await tester.tap(find.byTooltip('Suggest relationships'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('suggestion-0')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add 1'));
    await tester.pumpAndSettle();
    final rel = scope.modeler.model!.relationships.single;
    expect((rel.parent, rel.child, rel.columns.single.child), ('e1', 'e2', 'e2c2'));
    expect(rel.toMap()['origin'], 'suggested');
  });

  testWidgets('unsaved edits are saved before the project closes', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    scope.modeler.edit((ModelDoc m) => m.name = 'Renamed');
    engine.calls.clear();
    await scope.app.closeProject();
    await tester.pumpAndSettle();
    expect(engine.calls, <String>['saveModel', 'closeProject']);
    expect(ModelDoc.fromJson(engine.modelFiles['m1']!).name, 'Renamed');
    expect(scope.modeler.model, isNull);
    expect(find.text('Data models are kept in a project'), findsOneWidget);
  });

  testWidgets('versions restore as an undoable edit; delete asks first', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    final ctl = scope.modeler;
    await ctl.open('m1');
    await ctl.saveVersion('before cleanup');
    ctl.edit((ModelDoc m) => m.removeEntity('e2'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Versions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Restore'));
    await tester.pumpAndSettle();
    expect(ctl.model!.entities, hasLength(2));
    ctl.undo();
    expect(ctl.model!.entities, hasLength(1));

    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete model…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(engine.calls.where((String c) => c.startsWith('deleteModel')), isEmpty);

    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete model…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(engine.calls, contains('deleteModel:m1'));
    expect(ctl.model, isNull);
    expect(find.text('No data models yet'), findsOneWidget);
  });

  testWidgets('import from a connected database opens the new model', (WidgetTester tester) async {
    final engine = FakeEngine()..importSkipped = const <SkippedTableDto>[SkippedTableDto(table: 'audit', reason: 'permission denied')];
    final scope = await pumpModeler(tester, engine);
    final profile = await scope.connections.save(request('Warehouse', password: 'secret'));
    await scope.connections.connect(profile!.id);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Import from database'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('target-connection')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Warehouse').last);
    await tester.pumpAndSettle();
    // The only connection is chosen, with the tables of its current schema;
    // views and functions are not offered.
    expect(find.text('1 of 1'), findsOneWidget);
    expect(find.text('users'), findsOneWidget);
    expect(find.text('active_users'), findsNothing);
    await tester.tap(find.text('Import 1 table'));
    await tester.pumpAndSettle();
    expect(engine.calls, contains('importModel:${profile.id}:app:public.users:into=false'));
    expect(scope.modeler.model?.name, 'Warehouse app.public');
    expect(scope.modeler.model?.entities.single.name, 'users');
    // What was left out is listed with the reason.
    expect(find.text('Left out'), findsOneWidget);
    expect(find.text('audit: permission denied'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('import-done')));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('importing a model file opens the imported model', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpModeler(tester, engine);
    scope.app.notifications.clear();
    expect(await scope.modeler.importFile('/shared/sales.hdm.json'), isTrue);
    await tester.pumpAndSettle();
    expect(engine.calls, contains('importModelFile:/shared/sales.hdm.json'));
    expect(scope.modeler.model?.name, 'Imported');
    expect(scope.modeler.models.map((ModelSummaryDto m) => m.name), <String>['Imported']);
    expect(scope.app.notifications.records, isEmpty);
    // It is the stored model: an edit is saved under its id, not as another one.
    scope.modeler.edit((ModelDoc m) => m.name = 'Sales');
    await settleTimers(tester);
    expect(ModelDoc.fromJson(engine.modelFiles.values.single).name, 'Sales');
  });

  testWidgets('a model file that cannot be imported is reported and changes nothing', (WidgetTester tester) async {
    final engine = _RefusingImports();
    final scope = await pumpModeler(tester, engine);
    scope.app.notifications.clear();
    expect(await scope.modeler.importFile('/shared/broken.json'), isFalse);
    await tester.pumpAndSettle();
    expect(scope.modeler.model, isNull);
    expect(engine.modelFiles, isEmpty);
    expect(scope.app.notifications.records.single.notice.message, 'not a data model');
    expect(find.text('No data models yet'), findsOneWidget);
  });

  testWidgets('versions show local time, not the stored timestamp', (WidgetTester tester) async {
    const stamp = '2026-12-18T10:07:31.123456+00:00';
    final engine = _StampedVersions(stamp);
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Versions'));
    await tester.pumpAndSettle();
    expect(find.text('before cleanup'), findsOneWidget);
    expect(find.text(describeTime(stamp)), findsOneWidget);
    expect(find.text(stamp), findsNothing);
  });

  testWidgets('the search says how much it found, also when that is nothing', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    await tester.pumpAndSettle();
    final search = find.byKey(const ValueKey<String>('model-search'));
    await tester.enterText(search, 'total');
    await tester.pumpAndSettle();
    expect(find.text('1 found'), findsOneWidget, reason: 'orders, by its column');
    await tester.enterText(search, 'nothing like it');
    await tester.pumpAndSettle();
    expect(find.text('0 found'), findsOneWidget);
  });

  testWidgets('in a narrow window every command is still there, in the More menu', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpModeler(tester, engine, size: const Size(800, 560));
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    await tester.pumpAndSettle();
    expect(find.byTooltip('Generate DDL'), findsNothing);
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    for (final label in const <String>[
      'Compare with database',
      'Auto layout',
      'Suggest relationships',
      'Fit to screen',
      'Zoom in',
      'Zoom out',
      'Versions',
      'Export model file…',
      'Delete model…',
    ]) {
      expect(find.text(label), findsOneWidget);
    }
    await tester.tap(find.text('Generate DDL'));
    await tester.pumpAndSettle();
    expect(find.text('DDL for SQLite'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('apply-ddl')).hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('undo shows in the choices of the inspector', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    await tester.pumpAndSettle();
    final database = find.byKey(const ValueKey<String>('model-dialect'));
    await tester.tap(find.descendant(of: database, matching: find.text('SQLite')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('PostgreSQL').last);
    await tester.pumpAndSettle();
    expect(scope.modeler.model!.dialect, 'postgres');
    scope.modeler.undo();
    await tester.pumpAndSettle();
    expect(find.descendant(of: database, matching: find.text('SQLite')).hitTestable(), findsOneWidget);
  });

  testWidgets('a model that cannot be saved stays open with its edits until they are saved or given up', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpModeler(tester, engine, size: const Size(800, 560));
    engine.modelFiles['m1'] = shopJson();
    engine.modelFiles['m2'] = shopJson().replaceFirst('"m1"', '"m2"');
    final ctl = scope.modeler;
    await ctl.open('m1');
    await tester.pumpAndSettle();
    engine.saveFailure = 'the disk is full';
    ctl.edit((ModelDoc m) => m.name = 'Renamed');
    await settleTimers(tester);
    expect(find.byKey(const ValueKey<String>('model-save-problem')), findsOneWidget);
    expect(find.textContaining('the disk is full'), findsWidgets);
    expect(tester.takeException(), isNull);

    // Nothing that would replace or close it goes on.
    await tester.tap(find.byTooltip('All models'));
    await tester.pumpAndSettle();
    expect(ctl.model?.name, 'Renamed');
    expect(await ctl.open('m2'), isFalse);
    expect(await ctl.create('Other', 'sqlite'), isFalse);
    expect(await ctl.importFile('/shared/sales.hdm.json'), isFalse);
    expect(await ctl.reverseEngineer('c1', 'app', null, 'Imported'), isNull);
    expect(engine.modelFiles.keys, <String>['m1', 'm2'], reason: 'nothing was created that is not shown');
    expect(ctl.model?.name, 'Renamed');

    // The project stays open too, and the model is brought to the front.
    scope.app.setWorkspace(Workspace.home);
    await scope.app.closeProject();
    await tester.pumpAndSettle();
    expect(scope.app.project, isNotNull);
    expect(scope.app.workspace, Workspace.modeler);
    expect(ctl.model?.name, 'Renamed');

    // Saving works again.
    engine.saveFailure = null;
    await tester.tap(find.byKey(const ValueKey<String>('model-save-retry')));
    await tester.pumpAndSettle();
    expect(ModelDoc.fromJson(engine.modelFiles['m1']!).name, 'Renamed');
    expect(find.byKey(const ValueKey<String>('model-save-problem')), findsNothing);

    // Giving up the edits asks first, and then lets go.
    engine.saveFailure = 'the disk is full';
    ctl.edit((ModelDoc m) => m.name = 'Again');
    await settleTimers(tester);
    await tester.tap(find.byKey(const ValueKey<String>('model-save-discard')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(ctl.model?.name, 'Again');
    await tester.tap(find.byKey(const ValueKey<String>('model-save-discard')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Discard'));
    await tester.pumpAndSettle();
    expect(ctl.model, isNull);
    expect(ModelDoc.fromJson(engine.modelFiles['m1']!).name, 'Renamed');
    await scope.app.closeProject();
    await tester.pumpAndSettle();
    expect(scope.app.project, isNull);
  });

  testWidgets('saves never overlap, and closing waits for the last edit', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    final ctl = scope.modeler;
    await ctl.open('m1');
    engine.hold = true;
    ctl.edit((ModelDoc m) => m.name = 'First');
    final first = ctl.flush();
    ctl.edit((ModelDoc m) => m.name = 'Second');
    final closing = ctl.close();
    await tester.pump();
    expect(engine.held, hasLength(1), reason: 'an older save must not be able to finish last');
    engine.held[0].complete();
    await tester.pump();
    expect(engine.held, hasLength(2));
    expect(ctl.model?.name, 'Second');
    engine.held[1].complete();
    await first;
    await closing;
    await tester.pumpAndSettle();
    expect(ctl.model, isNull);
    expect(ModelDoc.fromJson(engine.modelFiles['m1']!).name, 'Second');
  });

  testWidgets('undoing during a save still leaves the undone state in the file', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    final ctl = scope.modeler;
    await ctl.open('m1');
    final original = ctl.model!.name;
    engine.hold = true;
    ctl.edit((ModelDoc m) => m.name = 'Changed');
    final saving = ctl.flush();
    ctl.undo();
    final closing = ctl.close();
    await tester.pump();
    engine.hold = false;
    engine.held.single.complete();
    await saving;
    await closing;
    await tester.pumpAndSettle();
    expect(ModelDoc.fromJson(engine.modelFiles['m1']!).name, original);
  });

  testWidgets('a deletion that fails keeps the model and its edits; one during a save does not bring it back', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    final ctl = scope.modeler;
    await ctl.open('m1');
    ctl.edit((ModelDoc m) => m.name = 'Renamed');
    engine.refuse = true;
    expect(await ctl.delete('m1'), isFalse);
    expect(ctl.model?.name, 'Renamed');
    await settleTimers(tester);
    expect(ModelDoc.fromJson(engine.modelFiles['m1']!).name, 'Renamed', reason: 'the pending save was not forgotten');

    engine
      ..refuse = false
      ..hold = true;
    ctl.edit((ModelDoc m) => m.name = 'Late');
    final saving = ctl.flush();
    final deleting = ctl.delete('m1');
    await tester.pump();
    engine.hold = false;
    engine.held.single.complete();
    await saving;
    expect(await deleting, isTrue);
    await settleTimers(tester);
    expect(engine.modelFiles, isEmpty);
    expect(ctl.model, isNull);
  });

  testWidgets('deleting the open model keeps its last edits in the history, or does not happen', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    final ctl = scope.modeler;
    await ctl.open('m1');
    engine.saveFailure = 'the disk is full';
    ctl.edit((ModelDoc m) => m.name = 'Last');
    expect(await ctl.delete('m1'), isFalse, reason: 'the copy in the history would lack the edits');
    expect(engine.modelFiles.keys, <String>['m1']);
    expect(ctl.model?.name, 'Last');

    engine.saveFailure = null;
    expect(await ctl.delete('m1'), isTrue);
    expect(ModelDoc.fromJson(engine.deleted!).name, 'Last');
    await settleTimers(tester);
    expect(engine.modelFiles, isEmpty);
    expect(ctl.model, isNull);
  });

  testWidgets('what is edited while another page saves for a project change is saved too', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    final ctl = scope.modeler;
    await ctl.open('m1');
    final other = Completer<void>();
    scope.app.addBeforeProjectChange(() => other.future);
    final closing = scope.app.closeProject();
    await tester.pump();
    ctl.edit((ModelDoc m) => m.name = 'Meanwhile');
    other.complete();
    await closing;
    await settleTimers(tester);
    expect(scope.app.project, isNull);
    expect(ModelDoc.fromJson(engine.modelFiles['m1']!).name, 'Meanwhile');
  });

  testWidgets('a model cannot be edited while the engine opens another project, and never goes into it', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpModeler(tester, engine);
    final first = scope.app.project!.path;
    engine.modelFiles['m1'] = shopJson();
    final ctl = scope.modeler;
    await ctl.open('m1');
    ctl.edit((ModelDoc m) => m.name = 'Before');
    await tester.pumpAndSettle();
    engine.openGate = Completer<void>();
    final opening = scope.app.openProject('/other/next.hdw');
    await tester.pump();
    expect(scope.app.changingProject, isTrue);
    ctl.edit((ModelDoc m) => m.name = 'Too late');
    ctl.undo();
    await tester.tap(find.byTooltip('Add table'), warnIfMissed: false);
    // The activity bar moves until the project is open.
    await tester.pump(const Duration(seconds: 1));
    expect(ctl.model?.name, 'Before');
    expect(ctl.model?.entities, hasLength(2));
    engine.openGate!.complete();
    expect(await opening, isTrue);
    await settleTimers(tester);
    expect(ctl.model, isNull);
    expect(engine.savedIn.map(((String, String) s) => s.$1).toSet(), <String>{first});
    expect(ModelDoc.fromJson(engine.savedIn.last.$2).name, 'Before');
  });

  testWidgets('a project that cannot be opened leaves the model open and editable', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    final ctl = scope.modeler;
    await ctl.open('m1');
    engine.openGate = Completer<void>();
    final opening = scope.app.openProject('/nowhere/missing.hdw');
    await tester.pump();
    expect(ctl.locked, isTrue);
    engine.openGate!.complete();
    expect(await opening, isFalse);
    await tester.pumpAndSettle();
    expect(ctl.locked, isFalse);
    await tester.tap(find.byTooltip('Add table'));
    await settleTimers(tester);
    expect(ModelDoc.fromJson(engine.modelFiles['m1']!).entities, hasLength(3));
  });

  testWidgets('a model still being read does not open in the next project', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    final ctl = scope.modeler;
    final gate = engine.loadGate = Completer<void>();
    final reading = ctl.open('m1');
    await tester.pump();
    expect(await scope.app.openProject('/other/next.hdw'), isTrue);
    gate.complete();
    expect(await reading, isFalse);
    await tester.pumpAndSettle();
    expect(ctl.model, isNull, reason: 'its edits would be written into the wrong project');
  });

  testWidgets('a deletion asked for in one project does not happen in the next', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    final ctl = scope.modeler;
    await ctl.open('m1');
    engine.openGate = Completer<void>();
    final opening = scope.app.openProject('/other/copy.hdw');
    await tester.pump();
    final deleting = ctl.delete('m1');
    await tester.pump();
    engine.openGate!.complete();
    await opening;
    expect(await deleting, isFalse);
    await tester.pumpAndSettle();
    expect(engine.modelFiles.keys, <String>['m1']);
  });

  testWidgets('while the engine changes the project a drag moves nothing and a result that comes back is refused aloud', (
    WidgetTester tester,
  ) async {
    final engine = _TroubledEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    engine.modelVersions['m1'] = <(String, String)>[('first', (ModelDoc.fromJson(shopJson())..name = 'Older').toJson())];
    final ctl = scope.modeler;
    await ctl.open('m1');
    engine.openGate = Completer<void>();
    // Begun after the modeler's page had saved.
    scope.app.addBeforeProjectChange(() async => ctl.beginDrag('e2'));
    final opening = scope.app.openProject('/nowhere/missing.hdw');
    await tester.pump();
    expect(ctl.locked, isTrue);
    final before = ctl.model!.toJson();
    ctl.dragBy(const Offset(160, 160));
    expect(ctl.model!.toJson(), before);
    expect(await ctl.restoreVersion('m1#0'), isFalse);
    expect(ctl.model!.toJson(), before);
    engine.openGate!.complete();
    expect(await opening, isFalse);
    await settleTimers(tester);
    expect(ctl.dirty, isFalse);
  });

  testWidgets('versions and suggestions that cannot be read are not shown as "none"', (WidgetTester tester) async {
    final engine = _TroubledEngine()..refuse = true;
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    await tester.pumpAndSettle();
    scope.app.notifications.clear();
    await tester.tap(find.byTooltip('Versions'));
    await tester.pumpAndSettle();
    expect(find.textContaining('No versions saved yet'), findsNothing);
    expect(scope.app.notifications.records.first.notice.message, contains('the history cannot be read'));
    await tester.tap(find.byTooltip('Suggest relationships'));
    await tester.pumpAndSettle();
    expect(find.textContaining('No likely relationships'), findsNothing);
    expect(scope.app.notifications.records.first.notice.message, contains('no answer'));
  });

  testWidgets('the drop choice of a comparison always matches the plan shown', (WidgetTester tester) async {
    final engine = _TroubledEngine();
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    final profile = await scope.connections.save(request('Warehouse', password: 'secret'));
    await scope.connections.connect(profile!.id);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Compare with database'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('target-connection')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Warehouse').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Compare'));
    await tester.pumpAndSettle();
    final drops = find.byKey(const ValueKey<String>('migration-drop-tables'));
    await tester.tap(drops);
    await tester.pumpAndSettle();
    expect(tester.widget<CheckboxListTile>(drops).value, isTrue);
    // The plan still drops tables, so the box may not say otherwise.
    engine.refuse = true;
    await tester.tap(drops);
    await tester.pumpAndSettle();
    expect(tester.widget<CheckboxListTile>(drops).value, isTrue);
  });

  testWidgets('a table whose only issue is a warning is not marked with an error', (WidgetTester tester) async {
    final engine = FakeEngine()
      ..modelIssues = const <ModelIssueDto>[
        ModelIssueDto(severity: 'warning', code: 'no_primary_key', message: 'orders has no key', entityId: 'e2'),
      ];
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    await settleTimers(tester);
    final card = find.byWidgetPredicate((Widget w) => w is EntityCard && w.entity.id == 'e2');
    expect(find.descendant(of: card, matching: find.byIcon(Icons.warning_amber_outlined)), findsOneWidget);
    expect(find.descendant(of: card, matching: find.byIcon(Icons.error_outline)), findsNothing);
  });

  testWidgets('the "Import file" button imports the file that was chosen', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpModeler(tester, engine, dialogs: const _PickedFile('/shared/sales.hdm.json'));
    await tester.tap(find.text('Import file'));
    await tester.pumpAndSettle();
    expect(engine.calls, contains('importModelFile:/shared/sales.hdm.json'));
    expect(scope.modeler.model?.name, 'Imported');
  });

  for (final size in const <Size>[Size(800, 560), Size(1024, 640), Size(1280, 720), Size(3840, 2160)]) {
    testWidgets('the editor lays out without overflow at ${size.width.toInt()}x${size.height.toInt()}', (WidgetTester tester) async {
      final engine = FakeEngine();
      final scope = await pumpModeler(tester, engine, size: size);
      expect(tester.takeException(), isNull, reason: 'model list');
      engine.modelFiles['m1'] = shopJson();
      await scope.modeler.open('m1');
      await tester.pumpAndSettle();
      for (final select in <void Function()>[
        () => scope.modeler.clearSelection(),
        () => scope.modeler.selectEntity('e1'),
        () => scope.modeler.selectAll(),
        () => scope.modeler.selectRelationship(scope.modeler.addRelationship('e1', 'e2', 'many_to_many')!),
      ]) {
        select();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'selection ${scope.modeler.selectedEntities} at $size');
      }
    });
  }

  // The file is one the engine wrote; crates/bridge/tests/modeler.rs reads it too.
  group('a model of format 2', () {
    Map<String, Object?> file() =>
        jsonDecode(File('../../crates/bridge/tests/data/format2.hdm.json').readAsStringSync()) as Map<String, Object?>;
    ModelDoc open() => ModelDoc.fromMap(file());

    test('keeps everything the app does not know', () {
      final m = file();
      expect(m['format_version'], 2);
      expect(m['source'], isNotNull);
      final entities = (m['entities']! as List<Object?>).cast<Map<String, Object?>>();
      for (final k in const <String>['uniques', 'indexes', 'checks', 'notes']) {
        expect(entities.any((Map<String, Object?> e) => e.containsKey(k)), isTrue, reason: k);
      }
      final columns = entities.expand((Map<String, Object?> e) => (e['columns']! as List<Object?>).cast<Map<String, Object?>>());
      for (final k in const <String>['native', 'identity', 'stored', 'collation', 'on_update']) {
        expect(columns.any((Map<String, Object?> c) => c.containsKey(k)), isTrue, reason: k);
      }
      expect(jsonDecode(open().toJson()), m);
      expect(jsonDecode(open().copy().toJson()), m);
    });

    testWidgets('and goes back to the engine whole after an edit', (WidgetTester tester) async {
      final engine = FakeEngine();
      final scope = await pumpModeler(tester, engine);
      final m = file();
      final id = m['id']! as String;
      engine.modelFiles[id] = jsonEncode(m);
      await scope.modeler.open(id);
      scope.modeler.edit((ModelDoc d) => d.entities.first.description = 'edited');
      expect(await scope.modeler.flush(), isTrue);
      ((m['entities']! as List<Object?>).first! as Map<String, Object?>)['description'] = 'edited';
      expect(jsonDecode(engine.modelFiles[id]!), m);
      scope.modeler.undo();
      expect(await scope.modeler.flush(), isTrue);
      expect(jsonDecode(engine.modelFiles[id]!), file());
    });

    test('loses the keys and indexes of a column that is removed, and no others', () {
      final m = open();
      List<Object?> keys(EntityDoc e, String kind) => e.extra[kind] as List<Object?>? ?? const <Object?>[];
      final e = m.entities.firstWhere((EntityDoc e) => keys(e, 'indexes').isNotEmpty);
      final before = keys(e, 'indexes').length + keys(e, 'uniques').length;
      final first = (keys(e, 'indexes').first! as Map<String, Object?>)['columns']! as List<Object?>;
      final gone = first.first! as String;
      m.removeColumn(e.id, gone);
      final left = <Object?>[...keys(e, 'indexes'), ...keys(e, 'uniques')];
      expect(left.length, lessThan(before));
      expect(jsonEncode(left), isNot(contains('"$gone"')));
    });

    test('a new type is no longer the spelling of the database', () {
      final c = open().entities.expand((EntityDoc e) => e.columns).firstWhere((ColumnDoc c) => c.extra['native'] != null);
      c.dataType = c.dataType;
      expect(c.toMap()['native'], isNotNull);
      c.dataType = 'varchar(9)';
      expect(c.toMap().containsKey('native'), isFalse);
      expect(c.toMap()['data_type'], 'varchar(9)');
    });

    testWidgets('gives a new foreign key column the exact type of its key', (WidgetTester tester) async {
      final engine = FakeEngine();
      final scope = await pumpModeler(tester, engine);
      final m = open();
      final parent = m.entities.first;
      final child = EntityDoc(id: 'new', name: 'new');
      parent.primaryKey.single.extra.addAll(<String, Object?>{'native': 'sqlite', 'collation': 'NOCASE'});
      m.entities.add(child);
      engine.modelFiles[m.id] = m.toJson();
      await scope.modeler.open(m.id);
      scope.modeler.addRelationship(parent.id, 'new', 'one_to_many');
      final fk = scope.modeler.model!.entity('new')!.columns.single;
      expect(fk.dataType, parent.primaryKey.single.dataType);
      expect(fk.extra, <String, Object?>{'native': 'sqlite', 'collation': 'NOCASE'}, reason: 'but it is not numbered');
      await scope.modeler.flush();
    });

    test('set default is an action that has a name', () {
      expect(RelationshipDoc.actions, contains('set_default'));
      expect(RelationshipDoc.actionLabel('set_default'), 'Set default');
    });
  });

  testWidgets('a suggestion over several columns names them all and keeps every pair', (WidgetTester tester) async {
    final engine = FakeEngine()
      ..modelSuggestions = const <RelationshipSuggestionDto>[
        RelationshipSuggestionDto(
          parentId: 'e1',
          childId: 'e2',
          columns: <ColumnPairDto>[
            ColumnPairDto(parent: 'e1c1', child: 'e2c1'),
            ColumnPairDto(parent: 'e1c2', child: 'e2c2'),
          ],
          cardinality: 'one_to_one',
          childOptional: false,
          confidence: 'medium',
          evidence: <String>['The names are the same.', 'It is a unique key.'],
        ),
      ];
    final scope = await pumpModeler(tester, engine);
    engine.modelFiles['m1'] = shopJson();
    await scope.modeler.open('m1');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Suggest relationships'));
    await tester.pumpAndSettle();
    expect(find.text('orders.(id, total) → customers.(id, name)'), findsOneWidget);
    expect(find.text('The names are the same. It is a unique key.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('suggestion-0')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add 1'));
    await tester.pumpAndSettle();
    expect(scope.modeler.model!.relationships.single.columns.map((ColumnPairDoc p) => (p.parent, p.child)), <(String, String)>[
      ('e1c1', 'e2c1'),
      ('e1c2', 'e2c2'),
    ]);
  });

  testWidgets('what was asked in one project does not happen in the next', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpModeler(tester, engine);
    final ctl = scope.modeler;
    engine.modelFiles['m1'] = shopJson();
    await ctl.refresh();
    await tester.pumpAndSettle();
    int refusals() => scope.app.notifications.records.where((r) => r.notice.message.contains('project changed')).length;

    // The question is open while the project changes: a copy has the same models.
    await tester.tap(find.byTooltip('Delete model'));
    await tester.pumpAndSettle();
    await scope.app.openProject('/other/copy.hdw');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(engine.modelFiles.keys, <String>['m1']);
    expect(refusals(), 1);

    await tester.tap(find.byTooltip('New model'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'Sales');
    await scope.app.openProject('/other/third.hdw');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create model'));
    await tester.pumpAndSettle();
    expect(engine.modelFiles.keys, <String>['m1']);
    expect(refusals(), 2);

    const was = '/other/copy.hdw';
    expect(await ctl.importFile('/shared/sales.hdm.json', project: was), isFalse);
    expect(await ctl.reverseEngineer('c1', 'app', null, 'Imported', project: was), isNull);
    expect(engine.modelFiles.keys, <String>['m1'], reason: 'the engine was not asked');
    await ctl.open('m1');
    expect(await ctl.saveVersion('v1', project: was), isFalse);
    expect(await ctl.restoreVersion('m1#0', project: was), isFalse);
    expect(engine.calls.where((String c) => c.startsWith('saveModelVersion')), isEmpty);
    await tester.pumpAndSettle();
  });
}
