import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:design_system/design_system.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/modeler/export_dialog.dart';
import 'package:handu_forge/src/modeler/model_doc.dart';
import 'package:handu_forge/src/modeler/table_dialogs.dart';
import 'package:handu_forge/src/platform/file_dialogs.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:material_ui/material_ui.dart';

import 'connections_test.dart' show request;
import 'fake_engine.dart';

/// Two schemas; `sales` has more tables than fit on a screen.
class _Server extends FakeEngine {
  List<ModelDialectDto>? known;
  Completer<DataCheckDto>? holdCheck;
  Completer<void>? holdLayout;
  Completer<void>? holdSuggestions;
  ModelExportDto? exported;
  ConvertResultDto Function(String json)? converted;

  /// What an import says, if not what [FakeEngine] does; the last entry may
  /// be an error to fail with.
  List<FutureOr<Object>>? events;

  @override
  Stream<ModelImportEventDto> importModelFromConnection(
    int job,
    String connectionId,
    String database,
    List<TableRefDto> tables,
    String name, {
    String? intoModelJson,
  }) async* {
    final said = events;
    if (said == null) {
      yield* super.importModelFromConnection(job, connectionId, database, tables, name, intoModelJson: intoModelJson);
      return;
    }
    calls.add(
      'importModel:$connectionId:$database:${tables.map((TableRefDto t) => '${t.schema}.${t.name}').join(',')}:into=${intoModelJson != null}',
    );
    for (final e in said) {
      final event = await e;
      if (event is! ModelImportEventDto) {
        throw event;
      }
      yield event;
    }
  }

  @override
  Future<List<String>> listSchemas(String id, String database) async => <String>['archive', 'public', 'sales'];

  @override
  Future<List<DbObjectInfoDto>> listDbObjects(String id, String database, String? schema) async {
    calls.add('listDbObjects:$schema');
    return <DbObjectInfoDto>[
      for (final name in switch (schema) {
        'sales' => <String>[for (var i = 0; i < 300; i++) 'order_$i'],
        'archive' => throw Exception('permission denied for schema archive'),
        _ => <String>['customers', 'users'],
      })
        DbObjectInfoDto(name: name, kind: 'table', detail: '', isRelation: true),
      const DbObjectInfoDto(name: 'a_view', kind: 'view', detail: '', isRelation: true),
    ];
  }

  @override
  Future<List<ModelDialectDto>> listModelDialects() async => known ?? await super.listModelDialects();

  @override
  Future<DataCheckDto> checkModelRelationship(
    String connectionId,
    String database,
    String modelJson,
    RelationshipSuggestionDto suggestion, {
    int sample = 1000,
  }) async {
    final answer = await super.checkModelRelationship(connectionId, database, modelJson, suggestion, sample: sample);
    return holdCheck == null ? answer : holdCheck!.future;
  }

  @override
  Future<String> autoLayoutModel(String modelJson) async {
    final done = await super.autoLayoutModel(modelJson);
    await holdLayout?.future;
    return done;
  }

  @override
  Future<List<RelationshipSuggestionDto>> suggestModelRelationships(String modelJson) async {
    final found = await super.suggestModelRelationships(modelJson);
    await holdSuggestions?.future;
    return found;
  }

  @override
  Future<ModelExportDto> exportModelText(String modelJson, String format, {List<String>? entityIds}) async =>
      exported ?? await super.exportModelText(modelJson, format, entityIds: entityIds);

  @override
  Future<ConvertResultDto> convertModelTypes(String modelJson, String dialect) async =>
      converted?.call(modelJson) ?? await super.convertModelTypes(modelJson, dialect);
}

class _SaveAs extends FileDialogs {
  const _SaveAs(this.path);

  final String path;

  @override
  Future<String?> saveLocation({required String suggestedName, required String label, required List<String> extensions}) async => path;
}

String shop({String dialect = 'postgres'}) => jsonEncode(<String, Object?>{
  'format_version': 2,
  'id': 'm1',
  'name': 'Shop',
  'dialect': dialect,
  'source': <String, Object?>{
    'database': 'app',
    'schemas': <Object?>['public'],
    'imported_at': '',
  },
  'entities': <Object?>[
    <String, Object?>{
      'id': 'e1',
      'name': 'customers',
      'columns': <Object?>[
        <String, Object?>{'id': 'c1', 'name': 'id', 'data_type': 'integer', 'nullable': false, 'primary_key': true},
        <String, Object?>{'id': 'c2', 'name': 'region', 'data_type': 'text', 'native': 'postgres'},
      ],
      'position': <String, Object?>{'x': 32.0, 'y': 32.0},
      'notes': <Object?>['Index ix_lower uses an expression'],
    },
    <String, Object?>{
      'id': 'e2',
      'name': 'orders',
      'columns': <Object?>[
        <String, Object?>{'id': 'o1', 'name': 'id', 'data_type': 'integer', 'nullable': false, 'primary_key': true},
        <String, Object?>{'id': 'o2', 'name': 'customer_id', 'data_type': 'integer'},
      ],
      'position': <String, Object?>{'x': 400.0, 'y': 32.0},
    },
  ],
  'relationships': <Object?>[
    <String, Object?>{
      'id': 'r1',
      'parent': 'e1',
      'child': 'e2',
      'cardinality': 'one_to_many',
      'columns': <Object?>[
        <String, Object?>{'parent': 'c1', 'child': 'o2'},
      ],
      'origin': 'declared',
    },
  ],
});

const RelationshipSuggestionDto _high = RelationshipSuggestionDto(
  parentId: 'e1',
  childId: 'e2',
  columns: <ColumnPairDto>[ColumnPairDto(parent: 'c1', child: 'o2')],
  cardinality: 'one_to_many',
  childOptional: true,
  confidence: 'high',
  evidence: <String>['The name says so.'],
);
const RelationshipSuggestionDto _low = RelationshipSuggestionDto(
  parentId: 'e2',
  childId: 'e1',
  columns: <ColumnPairDto>[ColumnPairDto(parent: 'o1', child: 'c1')],
  cardinality: 'one_to_one',
  childOptional: false,
  confidence: 'low',
  evidence: <String>['Only the types match.'],
);

Finder key(String k) => find.byKey(ValueKey<String>(k));

Future<AppScope> start(
  WidgetTester tester,
  FakeEngine engine, {
  bool connect = true,
  String? model,
  Size size = const Size(1600, 1000),
  FileDialogs dialogs = const FileDialogs(),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(HanduForgeApp(engine: engine, dialogs: dialogs, checkUpdatesOnLaunch: false, healthCheckInterval: null));
  await tester.pumpAndSettle();
  final scope = AppScope.of(tester.element(find.byType(Shell)));
  await scope.app.createProject('/home/projects', 'Demo');
  scope.app.setWorkspace(Workspace.modeler);
  if (connect) {
    final p = await scope.connections.save(request('Warehouse', password: 'secret'));
    await scope.connections.connect(p!.id);
  }
  if (model != null) {
    engine.modelFiles['m1'] = model;
    await scope.modeler.open('m1');
  }
  await tester.pumpAndSettle();
  return scope;
}

Future<void> tap(WidgetTester tester, Finder f) async {
  await tester.tap(f);
  await tester.pumpAndSettle();
}

Future<void> refresh(WidgetTester tester) async {
  await tap(tester, find.byTooltip('More'));
  await tap(tester, find.text('Refresh from database…'));
}

String importCall(FakeEngine engine) => engine.calls.lastWhere((String c) => c.startsWith('importModel:'));

void main() {
  testWidgets('tables are chosen from a tree that is read as it opens', (WidgetTester tester) async {
    final engine = _Server();
    await start(tester, engine);
    await tap(tester, find.text('Import from database'));
    // The current schema is open with all its tables; the others are not read.
    expect(find.text('2 of 2'), findsOneWidget);
    expect(find.text('a_view'), findsNothing);
    expect(engine.calls.where((String c) => c.startsWith('listDbObjects')), <String>['listDbObjects:public']);
    expect(find.text('Import 2 tables'), findsOneWidget);

    await tap(tester, key('import-public.users'));
    expect(find.text('1 of 2'), findsOneWidget);
    expect(find.text('Import 1 table'), findsOneWidget);

    await tap(tester, key('import-schema-sales'));
    expect(find.text('0 of 300'), findsOneWidget);
    expect(key('import-sales.order_299'), findsNothing, reason: 'rows are built as they come into view');
    await tester.enterText(key('import-filter'), 'ORDER_29');
    await tester.pumpAndSettle();
    await tap(tester, key('import-select-shown'));
    expect(find.text('11 of 300'), findsOneWidget);
    expect(find.text('Import 12 tables'), findsOneWidget);
    await tester.enterText(key('import-filter'), '');
    await tester.pumpAndSettle();
    expect(find.text('Import 12 tables'), findsOneWidget, reason: 'the filter only hides');

    // A schema that may not be read says so and does not get in the way.
    await tap(tester, key('import-schema-archive'));
    expect(find.textContaining('permission denied'), findsOneWidget);

    await tap(tester, key('import-start'));
    expect(importCall(engine), startsWith('importModel:'));
    expect(importCall(engine), contains(':app:public.customers,sales.order_29,sales.order_290,'));
    expect(find.text('Model imported'), findsOneWidget);
    await tap(tester, key('import-done'));
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('a whole schema is chosen with its checkbox', (WidgetTester tester) async {
    final engine = _Server();
    await start(tester, engine);
    await tap(tester, find.text('Import from database'));
    await tap(tester, find.descendant(of: key('import-schema-sales'), matching: find.byType(Checkbox)));
    expect(find.text('300 of 300'), findsOneWidget);
    expect(find.text('Import 302 tables'), findsOneWidget);
    await tap(tester, find.descendant(of: key('import-schema-public'), matching: find.byType(Checkbox)));
    expect(find.text('Import 300 tables'), findsOneWidget);
    expect(tester.widget<TextField>(key('import-name')).controller!.text, 'Warehouse app.sales');
  });

  testWidgets('progress is shown, and cancelling saves nothing', (WidgetTester tester) async {
    final end = Completer<Object>();
    final engine = _Server()..events = <FutureOr<Object>>[const ModelImportEventDto(done: 300, total: 1240, cancelled: false), end.future];
    final scope = await start(tester, engine);
    await tap(tester, find.text('Import from database'));
    await tester.tap(key('import-start'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Reading 300 of 1,240 tables'), findsOneWidget);
    await tester.tap(key('import-cancel'));
    await tester.pump();
    expect(engine.calls.where((String c) => c.startsWith('cancelModelImport:')), hasLength(1));
    expect(engine.calls.where((String c) => c.startsWith('cancelConnectionWork:')), hasLength(1));
    expect(find.text('Stopping…'), findsOneWidget);
    end.complete(const ModelImportEventDto(done: 300, total: 1240, cancelled: true));
    await tester.pumpAndSettle();
    // Back at the choice, which is as it was.
    expect(find.text('2 of 2'), findsOneWidget);
    expect(scope.modeler.model, isNull);
    expect(engine.modelFiles, isEmpty);
  });

  testWidgets('a failure is said in the dialog and the choice stays', (WidgetTester tester) async {
    final engine = _Server()..events = <FutureOr<Object>>[Exception('the server closed the connection')];
    final scope = await start(tester, engine);
    await tap(tester, find.text('Import from database'));
    await tap(tester, key('import-start'));
    expect(key('import-error'), findsOneWidget);
    expect(find.textContaining('the server closed the connection'), findsWidgets);
    expect(find.text('Import 2 tables'), findsOneWidget);
    expect(scope.modeler.model, isNull);
  });

  testWidgets('a long failure leaves room for the choice in a small window', (WidgetTester tester) async {
    final engine = _Server()..events = <FutureOr<Object>>[Exception('the server closed the connection ' * 30)];
    await start(tester, engine, size: const Size(800, 560));
    await tap(tester, find.text('Import from database'));
    await tester.enterText(key('import-filter'), 'u');
    await tester.pumpAndSettle();
    await tap(tester, key('import-start'));
    expect(tester.takeException(), isNull);
    expect(find.text('Schemas that are closed are not searched.'), findsOneWidget);
    expect(tester.getSize(key('import-tables')).height, greaterThan(HdsSize.rowHeight));
  });

  testWidgets('without a connection the dialog says what to do', (WidgetTester tester) async {
    await start(tester, _Server(), connect: false);
    await tap(tester, find.text('Import from database'));
    expect(find.textContaining('No database is connected'), findsOneWidget);
    await tap(tester, find.text('Close'));
  });

  group('refresh', () {
    ModelImportResultDto result(String json, {List<String> removed = const <String>[]}) => ModelImportResultDto(
      modelJson: json,
      skipped: const <SkippedTableDto>[],
      unresolvedForeignKeys: const <String>[],
      warnings: const <String>[],
      added: const <String>[],
      changed: const <String>['customers'],
      missing: const <String>['orders'],
      removedColumns: removed,
    );

    testWidgets('names the columns it removes and changes nothing before it is told to', (WidgetTester tester) async {
      final engine = _Server();
      final scope = await start(tester, engine, model: shop());
      final before = scope.modeler.model!.toJson();
      final next = ModelDoc.fromJson(before)..entity('e1')!.columns.removeWhere((ColumnDoc c) => c.id == 'c1');
      engine.events = <FutureOr<Object>>[
        ModelImportEventDto(done: 1, total: 1, result: result(next.toJson(), removed: <String>['customers.id']), cancelled: false),
      ];
      await refresh(tester);
      // Only the tables that the model has are chosen.
      expect(find.text('1 of 2'), findsOneWidget);
      expect(find.textContaining('The model was read from app (public)'), findsOneWidget);
      await tap(tester, key('import-start'));
      expect(importCall(engine), endsWith('public.customers:into=true'));
      expect(find.text('Columns that are removed from the model'), findsOneWidget);
      expect(find.text('customers.id'), findsOneWidget);
      expect(find.text('Relationships that lose a column'), findsOneWidget);
      expect(find.text('orders → customers'), findsOneWidget);
      expect(find.text('Not read, and kept as they are'), findsOneWidget);
      expect(scope.modeler.model!.toJson(), before);

      await tap(tester, key('import-apply'));
      expect(scope.modeler.model!.entity('e1')!.columns.map((ColumnDoc c) => c.name), <String>['region']);
      scope.modeler.undo();
      expect(scope.modeler.model!.toJson(), before, reason: 'one undo brings everything back');
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('names the relationships, keys, indexes and checks that go', (WidgetTester tester) async {
      final engine = _Server();
      final old = ModelDoc.fromJson(shop())
        ..entity('e1')!.setPart('indexes', null, <String, Object?>{
          'name': 'ix_mine',
          'columns': <Object?>['c2', 'c1'],
        })
        ..entity('e1')!.setPart('indexes', null, <String, Object?>{
          'name': 'ix_old',
          'columns': <Object?>['c2'],
        })
        ..entity('e1')!.setPart('uniques', null, <String, Object?>{
          'name': '',
          'columns': <Object?>['c2'],
        })
        ..entity('e1')!.setPart('uniques', null, <String, Object?>{
          'name': 'uq_id',
          'columns': <Object?>['c1'],
        })
        ..entity('e1')!.setPart('checks', null, <String, Object?>{'name': '', 'expression': 'id > 0'});
      await start(tester, engine, model: old.toJson());
      // What the engine does: the database has none of these any more, only
      // one of the indexes under another name.
      final next = ModelDoc.fromJson(old.toJson())..relationships.clear();
      next.entity('e1')!.column('c1')!.unique = true;
      next.entity('e1')!
        ..extra.remove('uniques')
        ..extra.remove('checks')
        ..extra['indexes'] = <Object?>[
          <String, Object?>{
            'name': 'ix_new',
            'columns': <Object?>['c2'],
          },
        ];
      engine.events = <FutureOr<Object>>[ModelImportEventDto(done: 1, total: 1, result: result(next.toJson()), cancelled: false)];
      await refresh(tester);
      await tap(tester, key('import-start'));
      expect(find.text('Relationships that are removed from the model'), findsOneWidget);
      expect(find.text('orders → customers'), findsOneWidget);
      expect(find.text('Keys, indexes and checks that are not in the database, and are removed'), findsOneWidget);
      expect(find.text('customers: index ix_mine (region, id)'), findsOneWidget);
      expect(find.text('customers: unique key (region)'), findsOneWidget);
      expect(find.text('customers: check id > 0'), findsOneWidget);
      expect(find.textContaining('uq_id'), findsNothing, reason: 'the column is unique, which says the same');
      expect(find.textContaining('ix_old'), findsNothing, reason: 'the same index has another name now');
      await tap(tester, find.text('Leave as it is'));
    });

    testWidgets('leaves the model alone when it is not taken over', (WidgetTester tester) async {
      final engine = _Server();
      final scope = await start(tester, engine, model: shop());
      final before = scope.modeler.model!.toJson();
      final next = ModelDoc.fromJson(before)..entity('e1')!.columns.removeLast();
      engine.events = <FutureOr<Object>>[
        ModelImportEventDto(done: 1, total: 1, result: result(next.toJson(), removed: <String>['customers.region']), cancelled: false),
      ];
      await refresh(tester);
      await tap(tester, key('import-start'));
      await tap(tester, find.text('Leave as it is'));
      expect(scope.modeler.model!.toJson(), before);
      expect(scope.modeler.canUndo, isFalse);
    });

    testWidgets('refuses a database of another kind', (WidgetTester tester) async {
      final engine = _Server();
      await start(tester, engine, model: shop(dialect: 'mysql'));
      await refresh(tester);
      expect(find.text('Choose a connection to see its tables.'), findsOneWidget);
      await tap(tester, key('target-connection'));
      expect(find.textContaining('the model is for MySQL / MariaDB'), findsWidgets);
    });
  });

  group('suggestions', () {
    Future<AppScope> suggest(WidgetTester tester, _Server engine) async {
      engine
        ..modelSuggestions = const <RelationshipSuggestionDto>[_low, _high]
        ..bridgeCandidates = const <String>['e2'];
      final scope = await start(tester, engine, model: shop());
      scope.modeler
        ..selectRelationship('r1')
        ..deleteSelection();
      await tester.pumpAndSettle();
      await tap(tester, find.byTooltip('Suggest relationships'));
      return scope;
    }

    testWidgets('are grouped, none is chosen, and the likely ones can be taken together', (WidgetTester tester) async {
      final scope = await suggest(tester, _Server());
      expect(find.text('High confidence'), findsOneWidget);
      expect(find.text('Medium confidence'), findsNothing);
      expect(find.text('Low confidence'), findsOneWidget);
      expect(find.text('orders.customer_id → customers.id'), findsOneWidget);
      expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Add')).onPressed, isNull);
      await tap(tester, find.text('Select all high (1)'));
      await tap(tester, key('mark-bridges'));
      await tap(tester, find.text('Add 1'));
      final r = scope.modeler.model!.relationships.single;
      expect((r.parent, r.child, r.origin), ('e1', 'e2', 'suggested'));
      expect(scope.modeler.model!.entity('e2')!.role, 'bridge');
      scope.modeler.undo();
      expect(scope.modeler.model!.relationships, isEmpty);
      expect(scope.modeler.model!.entity('e2')!.role, 'table', reason: 'it was one step');
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('for a table that was removed meanwhile are not offered', (WidgetTester tester) async {
      final engine = _Server()
        ..modelSuggestions = const <RelationshipSuggestionDto>[_low, _high]
        ..bridgeCandidates = const <String>['e2']
        ..holdSuggestions = Completer<void>();
      final scope = await start(tester, engine, model: shop());
      await tester.tap(find.byTooltip('Suggest relationships'));
      await tester.pump();
      scope.modeler
        ..selectEntity('e2')
        ..deleteSelection();
      engine.holdSuggestions!.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('?'), findsNothing);
      expect(find.textContaining('No likely relationships'), findsOneWidget);
      await tap(tester, find.text('Close').last);
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('are still offered after an undo while the engine worked', (WidgetTester tester) async {
      final engine = _Server()
        ..modelSuggestions = const <RelationshipSuggestionDto>[_high]
        ..holdSuggestions = Completer<void>();
      final scope = await start(tester, engine, model: shop());
      scope.modeler.edit((ModelDoc m) => m.name = 'Store', touches: const <String>[]);
      await tester.pump();
      await tester.tap(find.byTooltip('Suggest relationships'));
      await tester.pump();
      scope.modeler.undo();
      engine.holdSuggestions!.complete();
      await tester.pumpAndSettle();
      await tap(tester, find.text('Select all high (1)'));
      await tap(tester, find.text('Add 1'));
      expect(scope.modeler.model!.relationships, hasLength(2));
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('can be looked up in the data, one at a time, and stopped', (WidgetTester tester) async {
      final engine = _Server()..dataCheck = const DataCheckDto(sampled: 1000, matched: 940, distinct: 300, confidence: 'medium');
      await suggest(tester, engine);
      Future<void> check() async {
        await tap(tester, key('suggestion-check'));
        await tap(tester, key('target-connection'));
        await tap(tester, find.text('Warehouse').last);
        await tester.tap(find.widgetWithText(FilledButton, 'Check'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.pump(const Duration(milliseconds: 400));
      }

      await tap(tester, key('suggestion-1'));
      await check();
      await tester.pumpAndSettle();
      expect(engine.calls.where((String c) => c.startsWith('checkModelRelationship')), hasLength(1), reason: 'only the chosen one');
      expect(find.textContaining('940 of 1,000 values looked at are in the parent table'), findsOneWidget);
      expect(find.text('Medium confidence'), findsOneWidget, reason: 'the data made it less likely');
      expect(find.text('High confidence'), findsNothing);

      await tap(tester, key('suggestion-1'));
      engine.holdCheck = Completer<DataCheckDto>();
      await check();
      expect(find.textContaining('Checking 1 of 2'), findsOneWidget);
      await tester.tap(find.text('Stop checking'));
      await tester.pump();
      expect(engine.calls.where((String c) => c.startsWith('cancelConnectionWork:')), hasLength(1));
      engine.holdCheck!.completeError(Exception('cancelled'));
      await tester.pumpAndSettle();
      expect(engine.calls.where((String c) => c.startsWith('checkModelRelationship')), hasLength(2), reason: 'the second was not started');
      expect(find.textContaining('Not checked'), findsNothing, reason: 'it was stopped, it did not fail');
    });
  });

  testWidgets('a result that comes back after an edit, or during a drag, does not replace it', (WidgetTester tester) async {
    final engine = _Server();
    final scope = await start(tester, engine, model: shop());
    final ctl = scope.modeler;
    for (final change in <VoidCallback>[
      () => ctl.edit((ModelDoc m) => m.entity('e1')!.name = 'clients', touches: <String>['e1']),
      () => ctl
        ..beginDrag('e2')
        ..dragBy(const Offset(160, 160)),
    ]) {
      engine.holdLayout = Completer<void>();
      final done = ctl.autoLayout();
      await tester.pump();
      change();
      engine.holdLayout!.complete();
      expect(await done, isFalse);
      expect(scope.app.notifications.records.first.notice.message, contains('changed meanwhile'));
    }
    ctl.endDrag();
    expect(ctl.model!.entity('e1')!.name, 'clients');
    expect(ctl.model!.entity('e2')!.y, greaterThan(150));
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('a conversion says what it loses before it changes anything', (WidgetTester tester) async {
    final engine = _Server()
      ..converted = (String json) {
        final m = ModelDoc.fromJson(json)..dialect = 'mysql';
        return ConvertResultDto(
          modelJson: m.toJson(),
          changes: const <TypeChangeDto>[
            TypeChangeDto(entityId: 'e1', columnId: 'c1', from: 'integer', to: 'int'),
            TypeChangeDto(entityId: 'e2', columnId: 'o1', from: 'integer', to: 'integer'),
            TypeChangeDto(entityId: 'e1', columnId: 'c2', from: 'inet', to: 'varchar(45)', loss: 'Addresses are no longer checked'),
          ],
          notes: const <String>['The collation of customers.region was left out.'],
        );
      };
    final scope = await start(tester, engine, model: shop());
    Future<void> choose() async {
      await tap(tester, find.descendant(of: key('model-dialect'), matching: find.byType(DropdownButton<String>)));
      await tap(tester, find.text('MySQL / MariaDB').last);
    }

    await choose();
    expect(find.textContaining('customers.region: Addresses are no longer checked'), findsOneWidget);
    expect(find.text('The collation of customers.region was left out.'), findsOneWidget);
    expect(find.text('orders.id'), findsNothing, reason: 'its type stays as it is');
    expect(scope.modeler.model!.dialect, 'postgres');
    await tap(tester, find.text('Cancel'));
    expect(scope.modeler.model!.dialect, 'postgres');
    await choose();
    await tap(tester, key('convert-apply'));
    expect(scope.modeler.model!.dialect, 'mysql');
    scope.modeler.undo();
    expect(scope.modeler.model!.dialect, 'postgres');
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('the type a column has in the DDL is under its field, when it is another', (WidgetTester tester) async {
    final scope = await start(tester, _Server(), model: shop());
    scope.modeler.selectEntity('e2');
    await tester.pumpAndSettle();
    Future<String?> line(String type, {String? native}) async {
      scope.modeler.edit((ModelDoc m) => m.entity('e2')!.column('o2')!.setType(type, dialect: native));
      await tester.pumpAndSettle();
      final found = key('col-type-ddl-o2');
      return found.evaluate().isEmpty ? null : tester.widget<Text>(found).textSpan!.toPlainText();
    }

    expect(await line('integer'), isNull);
    expect(await line('varchar(20)'), isNull, reason: 'only the case is another');
    expect(await line('decimal(10,2)'), 'In the DDL: NUMERIC(10,2)');
    expect(await line("enum('a','bb')", native: 'mysql'), 'In the DDL: VARCHAR(2) (the list of allowed values is not kept)');
    expect(await line('geometry', native: 'mysql'), 'PostgreSQL has no type like this.');
    expect(await line('int; drop'), isNull, reason: 'the check of the model says what is wrong');
  });

  group('export as text', () {
    testWidgets('of the selected tables, in each format, into a file', (WidgetTester tester) async {
      final engine = _Server();
      final scope = await start(tester, engine, model: shop(), dialogs: const _SaveAs('/out/shop.dbml'));
      scope.modeler.selectEntity('e2');
      await tester.pumpAndSettle();
      await tap(tester, find.byTooltip('More'));
      await tap(tester, find.text('Export as text…'));
      expect(engine.calls, contains('exportModelText:sql:e2'));
      expect(find.text('-- sql'), findsOneWidget);
      await tap(tester, key('export-format'));
      await tap(tester, find.text('DBML').last);
      expect(find.text('-- dbml'), findsOneWidget);
      await tap(tester, key('export-scope'));
      await tap(tester, find.text('All (2)').last);
      expect(engine.calls, contains('exportModelText:dbml:null'));
      await tap(tester, key('export-save'));
      expect(engine.calls, contains('exportModelTextFile:dbml:/out/shop.dbml:null'));
      expect(find.byType(HdsDialog), findsNothing);
    });

    testWidgets('an existing file is replaced only when the person agrees', (WidgetTester tester) async {
      final dir = Directory.systemTemp.createTempSync('hds-export');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/shop';
      File(path).writeAsStringSync('mine');
      final engine = _Server()..existingFiles.add(path);
      final scope = await start(tester, engine, model: shop(), dialogs: _SaveAs(path));
      Iterable<String> exports() => engine.calls.where((String c) => c.contains(':$path'));
      Future<void> answer(String button) async {
        expect(find.text('Replace existing file?'), findsOneWidget);
        await tap(tester, find.text(button));
      }

      for (final button in <String>['Cancel', 'Replace']) {
        await tap(tester, find.byTooltip('More'));
        await tap(tester, find.text('Export model file…'));
        expect(exports(), isEmpty);
        await answer(button);
      }
      expect(exports(), <String>['exportModelFile:$path:replace']);

      engine.calls.clear();
      unawaited(showExportText(tester.element(find.text('Shop').first), scope.modeler));
      await tester.pumpAndSettle();
      await tap(tester, key('export-save'));
      await answer('Cancel');
      expect(exports(), isEmpty);
      expect(key('export-save'), findsOneWidget, reason: 'the choices are still there');
      await tap(tester, key('export-save'));
      await answer('Replace');
      expect(exports(), <String>['exportModelTextFile:sql:$path:null:replace']);
      expect(find.byType(HdsDialog), findsNothing);
    });

    testWidgets('says what keeps SQL from being written, and what a format leaves out', (WidgetTester tester) async {
      final engine = _Server()
        ..exported = const ModelExportDto(
          warnings: <String>[],
          issues: <ModelIssueDto>[
            ModelIssueDto(severity: 'error', code: 'empty_table', message: 'customers has no columns', entityId: 'e1'),
          ],
        );
      final scope = await start(tester, engine, model: shop());
      unawaited(showExportText(tester.element(find.text('Shop').first), scope.modeler));
      await tester.pumpAndSettle();
      expect(find.textContaining('customers has no columns'), findsOneWidget);
      expect(tester.widget<FilledButton>(key('export-save')).onPressed, isNull);
      engine.exported = ModelExportDto(
        text: <String>[for (var i = 0; i < 5000; i++) 'line $i'].join('\n'),
        warnings: const <String>['Checks cannot be written as DBML.'],
        issues: const <ModelIssueDto>[],
      );
      await tap(tester, key('export-format'));
      await tap(tester, find.text('DBML').last);
      expect(find.text('Checks cannot be written as DBML.'), findsOneWidget);
      final preview = tester.widget<SelectableText>(key('export-preview')).data!;
      expect(preview.split('\n'), hasLength(400));
      expect(find.textContaining('The preview shows the first 400 lines'), findsOneWidget);
    });
  });

  group('inspector', () {
    testWidgets('edits what only format 2 has', (WidgetTester tester) async {
      final scope = await start(tester, _Server(), model: shop(), size: const Size(1600, 2400));
      final ctl = scope.modeler..selectEntity('e1');
      await tester.pumpAndSettle();
      ColumnDoc column() => ctl.model!.entity('e1')!.column('c1')!;
      Future<void> pick(String field, String label) async {
        await tap(tester, find.descendant(of: key(field), matching: find.byType(DropdownButton<String>)));
        await tap(tester, find.text(label).last);
      }

      Future<void> type(String field, String text) async {
        await tester.enterText(find.descendant(of: key(field), matching: find.byType(TextField)), text);
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
      }

      await tap(tester, key('col-more-c1'));
      await pick('col-identity-c1', 'Always by the database');
      await type('col-identity-start-c1', '1000');
      expect(column().extra['identity'], <String, Object?>{'always': true, 'start': 1000});
      await type('col-identity-start-c1', 'abc');
      expect(column().identityStart, 1000);
      await type('col-collation-c1', '"C"');
      expect(column().collation, '"C"');
      await pick('col-identity-c1', 'No');
      expect(column().extra.containsKey('identity'), isFalse);
      expect(key('col-on-update-c1'), findsNothing, reason: 'only MySQL has it');

      // Notes of the import are shown and stay.
      expect(find.text('Index ix_lower uses an expression'), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      expect(ctl.model!.entity('e1')!.notes, hasLength(1));
    });

    testWidgets('adds, changes and removes keys, indexes and checks', (WidgetTester tester) async {
      final scope = await start(tester, _Server(), model: shop(), size: const Size(1600, 2400));
      final ctl = scope.modeler..selectEntity('e1');
      await tester.pumpAndSettle();
      EntityDoc table() => ctl.model!.entity('e1')!;

      await tap(tester, key('add-key'));
      await tap(tester, find.text('Index…'));
      expect(tester.widget<FilledButton>(key('key-save')).onPressed, isNull, reason: 'an index needs a column');
      await tap(tester, key('key-column-c2'));
      await tap(tester, key('key-column-c1'));
      await tester.enterText(key('key-name'), 'ix_region');
      await tap(tester, key('key-save'));
      expect(table().parts('indexes').single, <String, Object?>{
        'name': 'ix_region',
        'columns': <Object?>['c2', 'c1'],
        'unique': false,
      });
      expect(find.text('region, id'), findsOneWidget);

      await tap(tester, find.descendant(of: key('indexes-0'), matching: find.byTooltip('Edit')));
      expect(find.byType(KeyDialog), findsOneWidget);
      await tap(tester, key('key-unique'));
      await tap(tester, key('key-save'));
      expect(table().parts('indexes').single['unique'], isTrue);

      await tap(tester, key('add-check'));
      await tester.enterText(key('check-expression'), 'id > 0');
      await tester.pumpAndSettle();
      await tap(tester, key('check-save'));
      expect(table().parts('checks').single, <String, Object?>{'name': '', 'expression': 'id > 0'});
      await tap(tester, find.descendant(of: key('checks-0'), matching: find.byTooltip('Remove')));
      expect(table().extra.containsKey('checks'), isFalse, reason: 'as the engine writes a table without checks');
      ctl.undo();
      expect(table().parts('checks'), hasLength(1));
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('offers the types and actions of the database, and keeps an action it does not have', (WidgetTester tester) async {
      final engine = _Server()
        ..known = const <ModelDialectDto>[
          ModelDialectDto(
            token: 'postgres',
            label: 'PostgreSQL',
            schemas: true,
            foreignKeys: 'alterable',
            onDelete: <String>['no_action', 'cascade'],
            onUpdate: <String>['no_action'],
            nativeTypes: <String>['jsonb', 'inet'],
            ddlTested: false,
          ),
        ];
      final json = jsonDecode(shop()) as Map<String, Object?>;
      ((json['relationships']! as List<Object?>).single! as Map<String, Object?>)['on_update'] = 'set_default';
      final scope = await start(tester, engine, model: jsonEncode(json));
      expect(find.textContaining('has not been run on a server by our tests'), findsOneWidget);
      final ctl = scope.modeler..selectEntity('e1');
      await tester.pumpAndSettle();
      await tap(tester, find.byTooltip('Common types').first);
      expect(find.text('PostgreSQL types'), findsOneWidget);
      expect(find.text('Portable types'), findsOneWidget);
      await tap(tester, find.text('inet'));
      final c = ctl.model!.entity('e1')!.column('c1')!;
      expect((c.dataType, c.native), ('inet', 'postgres'));

      ctl.selectRelationship('r1');
      await tester.pumpAndSettle();
      expect(key('rel-origin'), findsOneWidget);
      List<String?> values(String field) => <String?>[
        for (final i
            in tester.widget<DropdownButton<String>>(find.descendant(of: key(field), matching: find.byType(DropdownButton<String>))).items!)
          i.value,
      ];
      expect(values('rel-on-delete-r1'), <String>['no_action', 'cascade']);
      expect(values('rel-on-update-r1'), <String>['no_action', 'set_default']);
      await tester.pump(const Duration(seconds: 2));
    });
  });

  testWidgets('the dialogs fit into a small window', (WidgetTester tester) async {
    final engine = _Server()
      ..modelSuggestions = const <RelationshipSuggestionDto>[_low, _high]
      ..bridgeCandidates = const <String>['e2'];
    await start(tester, engine, model: shop(), size: const Size(800, 560));
    for (final (open, close) in const <(String, String)>[
      ('Refresh from database…', 'Cancel'),
      ('Export as text…', 'Close'),
      ('Suggest relationships', 'Cancel'),
    ]) {
      await tap(tester, find.byTooltip('More'));
      await tester.ensureVisible(find.text(open));
      await tester.pumpAndSettle();
      await tap(tester, find.text(open));
      expect(tester.takeException(), isNull, reason: open);
      expect(find.byType(HdsDialog), findsOneWidget);
      await tap(tester, find.text(close).last);
    }
  });
}
