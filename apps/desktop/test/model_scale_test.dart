import 'dart:convert';

import 'package:design_system/design_system.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/modeler/model_canvas.dart';
import 'package:handu_forge/src/modeler/model_doc.dart';
import 'package:handu_forge/src/modeler/model_index.dart';
import 'package:handu_forge/src/modeler/model_routes.dart';
import 'package:handu_forge/src/modeler/table_list.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';

const int tables = 1000;
const int perRow = 40;

/// 1,000 tables in two schemas; each refers to the one before it.
String large() => jsonEncode(<String, Object?>{
  'format_version': 1,
  'id': 'large',
  'name': 'Large',
  'dialect': 'postgres',
  'entities': <Object?>[
    for (var i = 0; i < tables; i++)
      <String, Object?>{
        'id': 'e$i',
        'name': 't_${'$i'.padLeft(4, '0')}',
        'schema': i.isEven ? 'sales' : 'stock',
        'columns': <Object?>[
          <String, Object?>{'id': 'e${i}c0', 'name': 'id', 'data_type': 'bigint', 'nullable': false, 'primary_key': true},
          <String, Object?>{'id': 'e${i}c1', 'name': 'parent_id', 'data_type': 'bigint'},
          for (var c = 2; c < 10; c++) <String, Object?>{'id': 'e${i}c$c', 'name': 'column_$c', 'data_type': 'text'},
        ],
        'position': <String, Object?>{'x': (i % perRow) * 320.0, 'y': (i ~/ perRow) * 400.0},
      },
  ],
  'relationships': <Object?>[
    for (var i = 1; i < tables; i++)
      <String, Object?>{
        'id': 'r$i',
        'parent': 'e${i - 1}',
        'child': 'e$i',
        'cardinality': 'one_to_many',
        'columns': <Object?>[
          <String, Object?>{'parent': 'e${i - 1}c0', 'child': 'e${i}c1'},
        ],
      },
  ],
});

Future<AppScope> open(WidgetTester tester, {Size size = const Size(1440, 900)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final engine = FakeEngine();
  await tester.pumpWidget(HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, healthCheckInterval: null));
  await tester.pumpAndSettle();
  final scope = AppScope.of(tester.element(find.byType(Shell)));
  await scope.app.createProject('/home/projects', 'Demo');
  scope.app.setWorkspace(Workspace.modeler);
  engine.modelFiles['large'] = large();
  await scope.modeler.open('large');
  await tester.pumpAndSettle();
  return scope;
}

TransformationController transformOf(WidgetTester tester) => tester.widget<ModelCanvas>(find.byType(ModelCanvas)).transform;

int cards(WidgetTester tester) => tester.widgetList(find.byType(EntityCard)).length;

void main() {
  test('the index finds the same cards, keys and neighbours as looking at all of them', () {
    final m = ModelDoc.fromJson(large());
    final index = ModelIndex(m);
    const view = Rect.fromLTWH(3000, 1000, 1400, 900);
    expect(index.cards.query(view).toSet(), <int>{
      for (final (i, e) in m.entities.indexed)
        if (CardMetrics.rect(e).overlaps(view)) i,
    });
    expect(index.foreignKeysOf('e5'), <String>{'e5c1'});
    expect(index.related(<String>['e5'], 1), <String>{'e4', 'e5', 'e6'});
    expect(index.related(<String>['e5'], 3), <String>{for (var i = 2; i <= 8; i++) 'e$i'});
    final stamp = index.stamp;
    m.entity('e5')!
      ..x = 50000
      ..y = 0;
    index.moved('e5');
    expect(index.stamp, isNot(stamp));
    expect(index.cards.hit(const Offset(50010, 10)), 5);
  });

  test('only lines in view are worked out, and after a move only those near the moved table', () {
    final m = ModelDoc.fromJson(large());
    final index = ModelIndex(m);
    final routes = ModelRoutes();
    const view = Rect.fromLTWH(0, 0, 1400, 900);
    void draw() {
      for (final r in m.relationships) {
        routes.line(index, r, visible: view);
      }
    }

    draw();
    final first = routes.worked;
    expect(first, inInclusiveRange(5, 60));
    draw();
    expect(routes.worked, first, reason: 'nothing changed');
    m.entity('e1')!.y += 16;
    index.moved('e1');
    draw();
    // Its own two, and those that may have to run around it.
    expect(routes.worked - first, inInclusiveRange(2, 12));
    for (final r in m.relationships.take(20)) {
      final fresh = relationshipRoute(m, r);
      expect(routes.line(index, r), fresh);
    }
  });

  testWidgets('of 1,000 tables only those in view have a card', (WidgetTester tester) async {
    final scope = await open(tester);
    final transform = transformOf(tester);
    expect(tester.takeException(), isNull);
    // The whole model is shown first: too small for cards, so none is built.
    expect(cards(tester), 0);

    transform.value = Matrix4.identity();
    await tester.pumpAndSettle();
    expect(cards(tester), inInclusiveRange(2, 40));
    expect(find.text('sales.t_0000'), findsWidgets);

    // Somewhere else, and at the size where a card says less.
    transform.value = Matrix4.identity()
      ..translateByDouble(-3000, -1500, 0, 1)
      ..scaleByDouble(0.4, 0.4, 0.4, 1);
    await tester.pumpAndSettle();
    expect(cards(tester), inInclusiveRange(10, 120));
    expect(tester.widget<EntityCard>(find.byType(EntityCard).first).compact, isTrue);
    expect(scope.modeler.model!.entities, hasLength(tables));
  });

  testWidgets('an edit or a move in a large model builds and draws only what is in view', (WidgetTester tester) async {
    final scope = await open(tester);
    final ctl = scope.modeler;
    transformOf(tester).value = Matrix4.identity();
    await tester.pumpAndSettle();
    final before = ctl.routes.worked;
    final card = find.byWidgetPredicate((Widget w) => w is EntityCard && w.entity.id == 'e1');
    await tester.drag(card, const Offset(40, 48), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(ctl.model!.entity('e1')!.x, isNot(320));
    expect(ctl.canUndo, isTrue);
    expect(ctl.routes.worked - before, lessThan(60), reason: 'of 999 lines');
    ctl.undo();
    await tester.pumpAndSettle();
    expect(ctl.model!.entity('e1')!.x, 320);
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('moving all tables builds only the cards in view', (WidgetTester tester) async {
    final scope = await open(tester);
    final ctl = scope.modeler;
    transformOf(tester).value = Matrix4.identity();
    ctl
      ..selectAll()
      ..beginDrag('e1')
      ..dragBy(const Offset(32, 32));
    await tester.pump();
    expect(cards(tester), inInclusiveRange(2, 40));
    ctl.endDrag();
    expect(ctl.model!.entity('e999')!.y, isNot((999 ~/ perRow) * 400.0));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('a card that snaps back to its place is drawn there', (WidgetTester tester) async {
    final scope = await open(tester);
    final ctl = scope.modeler;
    transformOf(tester).value = Matrix4.identity();
    await tester.pumpAndSettle();
    ctl
      ..beginDrag('e1')
      ..dragBy(const Offset(0, 7))
      ..endDrag();
    await tester.pumpAndSettle();
    final e = ctl.model!.entity('e1')!;
    expect((e.x, e.y), (320, 0));
    expect(ctl.canUndo, isFalse);
    expect(ctl.index.cards[1], CardMetrics.rect(e));
  });

  testWidgets('two fingers on a trackpad move the view and not the table below them', (WidgetTester tester) async {
    final scope = await open(tester);
    final transform = transformOf(tester)..value = Matrix4.identity();
    await tester.pumpAndSettle();
    final at = tester.getCenter(find.byWidgetPredicate((Widget w) => w is EntityCard && w.entity.id == 'e1'));
    final fingers = await tester.createGesture(kind: PointerDeviceKind.trackpad);
    await fingers.panZoomStart(at);
    await fingers.panZoomUpdate(at, pan: const Offset(-40, -40));
    await fingers.panZoomUpdate(at, pan: const Offset(-80, -80));
    await fingers.panZoomEnd();
    await tester.pumpAndSettle();
    expect(transform.value, isNot(Matrix4.identity()));
    expect(scope.modeler.canUndo, isFalse);
    expect(scope.modeler.selectedEntities, isEmpty);
  });

  testWidgets('from far away a table can still be selected and moved', (WidgetTester tester) async {
    final scope = await open(tester);
    final ctl = scope.modeler;
    transformOf(tester).value = Matrix4.identity()..scaleByDouble(0.2, 0.2, 0.2, 1);
    await tester.pumpAndSettle();
    expect(cards(tester), 0);
    final origin = tester.getTopLeft(find.byType(ModelCanvas));
    final at = origin + CardMetrics.rect(ctl.model!.entity('e41')!).center * 0.2;
    await tester.tapAt(at);
    // A second tap could still make it a double click.
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(ctl.selectedEntities, <String>{'e41'});
    final x = ctl.model!.entity('e41')!.x;
    await tester.dragFrom(at, const Offset(64, 0), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(ctl.model!.entity('e41')!.x, greaterThan(x + 100));
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('the list holds every table, finds one and brings it into view', (WidgetTester tester) async {
    final scope = await open(tester);
    expect(find.byType(ModelTableList), findsOneWidget, reason: 'shown at first in a large model');
    expect(find.text('Tables (1000)'), findsOneWidget);
    expect(find.text('sales'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('table-e0')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('table-e998')), findsNothing, reason: 'rows are built as they come into view');

    await tester.enterText(find.byKey(const ValueKey<String>('table-filter')), 't_0777');
    await tester.pumpAndSettle();
    expect(find.text('Tables (1 of 1000)'), findsOneWidget);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(scope.modeler.selectedEntities, <String>{'e777'});
    final card = find.byWidgetPredicate((Widget w) => w is EntityCard && w.entity.id == 'e777');
    expect(tester.getRect(card).center, offsetMoreOrLessEquals(tester.getRect(find.byType(ModelCanvas)).center, epsilon: 2));

    await tester.tap(find.byTooltip('Hide the list of tables').last);
    await tester.pumpAndSettle();
    expect(find.byType(ModelTableList).hitTestable(), findsNothing);
    await tester.tap(find.byTooltip('List of tables'));
    await tester.pumpAndSettle();
    expect(find.byType(ModelTableList).hitTestable(), findsOneWidget);
  });

  testWidgets('the list keeps its width when the page is left and in the preferences', (WidgetTester tester) async {
    final scope = await open(tester);
    double width() => tester.getSize(find.byType(ModelTableList)).width;
    final before = width();
    final edge = tester.getRect(find.byType(ModelTableList));
    await tester.dragFrom(edge.centerRight + const Offset(2, 0), const Offset(90, 0), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    final wide = width();
    expect(wide, greaterThan(before + 40));
    expect(scope.app.layout.modelerTablesWidth, wide);
    scope.app.setWorkspace(Workspace.home);
    await tester.pumpAndSettle();
    scope.app.setWorkspace(Workspace.modeler);
    await tester.pumpAndSettle();
    expect(width(), wide);
  });

  testWidgets('Enter in the search goes from match to match', (WidgetTester tester) async {
    final scope = await open(tester);
    final field = find.byKey(const ValueKey<String>('model-search'));
    // The field keeps the focus, so Enter can be pressed again and again.
    await tester.enterText(field, 't_001');
    final seen = <String>[];
    for (var i = 0; i < 11; i++) {
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      seen.add(scope.modeler.selectedEntities.single);
    }
    expect(seen, <String>[for (var i = 10; i < 20; i++) 'e$i', 'e10']);
  });

  testWidgets('related tables stay clear while the others are dimmed', (WidgetTester tester) async {
    final scope = await open(tester, size: const Size(1920, 1080));
    transformOf(tester).value = Matrix4.identity();
    scope.modeler.selectEntity('e1');
    await tester.pumpAndSettle();
    Set<String>? focus() => tester.widget<ModelCanvas>(find.byType(ModelCanvas)).focus;
    expect(focus(), isNull);
    await tester.tap(find.byTooltip('Show related tables'));
    await tester.pumpAndSettle();
    expect(focus(), <String>{'e0', 'e1', 'e2'});
    await tester.tap(find.byKey(const ValueKey<String>('related-2')));
    await tester.pumpAndSettle();
    expect(focus(), <String>{'e0', 'e1', 'e2', 'e3'});
    expect(find.text('4 tables within'), findsOneWidget);
    await tester.tap(find.byTooltip('Show all tables').last);
    await tester.pumpAndSettle();
    expect(focus(), isNull);
  });

  testWidgets('the parent of a relationship is looked for by name', (WidgetTester tester) async {
    await open(tester);
    await tester.tap(find.byTooltip('Add relationship'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('rel-parent')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey<String>('table-picker-filter')), 'stock.t_0999');
    await tester.pumpAndSettle();
    await tester.tap(find.text('stock.t_0999').last);
    await tester.pumpAndSettle();
    expect(find.descendant(of: find.byType(HdsDialog), matching: find.text('stock.t_0999')), findsOneWidget);
  });

  testWidgets('a large model lays out without overflow in small and large windows', (WidgetTester tester) async {
    for (final size in const <Size>[Size(800, 560), Size(1024, 640), Size(1280, 720), Size(3840, 2160)]) {
      await open(tester, size: size);
      expect(tester.takeException(), isNull, reason: '$size');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
    }
  });
}
