// The Catalog and Pipelines pages with content in the smallest window
// (800×560), drawn with the app's own fonts: a layout that overflows fails.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/catalog/catalog_controller.dart';
import 'package:handu_forge/src/rust/api/quality.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:material_ui/material_ui.dart';

import 'catalog_test.dart' show key, ordersKey, withCatalog;
import 'fake_engine.dart';
import 'golden_fonts.dart';
import 'prep_test.dart' show settle;

Future<AppScope> pumpSmall(WidgetTester tester, FakeEngine engine) async {
  tester.view.physicalSize = const Size(800, 560);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, healthCheckInterval: null));
  await tester.pumpAndSettle();
  final scope = AppScope.of(tester.element(find.byType(Shell)));
  await scope.app.createProject('/home/projects', 'Demo');
  return scope;
}

class _FullDisk extends FakeEngine {
  bool full = false;

  final String reason = 'could not write /home/projects/Demo/file.json.tmp: No space left on device (os error 28)';

  Never _refuse() => throw Exception(reason);

  @override
  Future<void> savePipeline(String pipelineJson) async => full ? _refuse() : super.savePipeline(pipelineJson);

  @override
  Future<void> saveRecipe(String recipeJson) async => full ? _refuse() : super.saveRecipe(recipeJson);
}

/// A rule of the orders table, not approved here.
QualityRuleDto rule(String id, String name, {required String kind, String severity = 'failure'}) => QualityRuleDto(
  id: id,
  asset: ordersKey,
  name: name,
  description: '',
  kind: kind,
  column: 'email',
  columns: const <String>[],
  valueType: 'integer',
  values: const <String>[],
  pattern: '',
  refAsset: '',
  refColumns: const <String>[],
  maxAgeHours: 24,
  expectedColumns: const <QualityExpectedColumnDto>[],
  allowExtra: false,
  tolerancePercent: 0,
  sql: 'SELECT 1',
  code: '',
  severity: severity,
  enabled: true,
  updatedAt: '',
  approved: false,
);

void main() {
  setUpAll(() => loadGoldenFonts('../../packages/design_system/fonts'));

  testWidgets('every view of the catalog fits, with its commands in reach', (WidgetTester tester) async {
    final scope = await pumpSmall(tester, withCatalog());
    scope.app.setWorkspace(Workspace.catalog);
    await settle(tester);
    for (final v in CatalogView.values) {
      scope.catalog.setView(v);
      await settle(tester);
      expect(find.byKey(key('cat-refresh')).hitTestable(), findsOneWidget, reason: v.name);
      expect(find.byKey(key('cat-scan')).hitTestable(), findsOneWidget, reason: v.name);
    }
    expect(find.byKey(key('cat-new-term')).hitTestable(), findsOneWidget);
  });

  testWidgets('a quality rule fits with its result, its warning and its approval', (WidgetTester tester) async {
    final engine = withCatalog();
    engine.qualityRuleMap['email'] = rule('email', 'Every order has an email address', kind: 'not_null', severity: 'warning');
    engine.qualityRuleMap['sql'] = rule('sql', 'No order without a customer', kind: 'custom_sql');
    final scope = await pumpSmall(tester, engine);
    scope.app.setWorkspace(Workspace.catalog);
    scope.catalog.setView(CatalogView.quality);
    await settle(tester);
    await scope.catalog.quality.run();
    await settle(tester);
    expect(find.text('Every order has an email address'), findsOneWidget);
    expect(find.text('Warns only'), findsOneWidget);
    expect(find.text('Review and approve…'), findsOneWidget);
  });

  testWidgets('a long table name does not push the commands of the quality bar out', (WidgetTester tester) async {
    const long = 'warehouse:sales/main/customer_orders_with_a_really_long_table_name_2026_final';
    final engine = withCatalog();
    engine.catalog[long] = fakeCatalogAsset(key: long, name: long.split('/').last, source: 'warehouse:sales');
    final scope = await pumpSmall(tester, engine);
    scope.app.setWorkspace(Workspace.catalog);
    await scope.catalog.showQuality(long);
    await settle(tester);
    expect(find.byKey(key('q-run')).hitTestable(), findsOneWidget);
    expect(find.byKey(key('q-add')).hitTestable(), findsOneWidget);
  });

  testWidgets('the pipeline toolbar fits with problems, and with a failed run to resume', (WidgetTester tester) async {
    final engine = withCatalog();
    final scope = await pumpSmall(tester, engine);
    scope.app.setWorkspace(Workspace.pipelines);
    final json = jsonDecode(await engine.createPipeline('Nightly load of all orders')) as Map<String, Object?>;
    json['activities'] = <Object?>[
      <String, Object?>{'id': 'a', 'name': 'Load', 'type': 'warehouse_load', 'warehouse': '', 'table': 'orders'},
    ];
    final id = json['id']! as String;
    engine.pipelineFiles[id] = jsonEncode(json);
    await scope.pipelines.refresh();
    await scope.pipelines.open(id);
    await settle(tester);
    expect(find.byKey(key('pipeline-issues')).hitTestable(), findsOneWidget);
    expect(find.byKey(key('add-activity')).hitTestable(), findsOneWidget);
    expect(find.byKey(key('pipeline-run')).hitTestable(), findsOneWidget);

    engine.pipelineFailures['a'] = 'the file is gone';
    json['activities'] = <Object?>[
      <String, Object?>{'id': 'a', 'name': 'Pause', 'type': 'wait', 'seconds': 1},
    ];
    engine.pipelineFiles[id] = jsonEncode(json);
    await scope.pipelines.close();
    await scope.pipelines.open(id);
    await settle(tester);
    await tester.tap(find.byKey(key('pipeline-run')));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 600));
    }
    await tester.pumpAndSettle();
    expect(find.byKey(key('pipeline-resume')).hitTestable(), findsOneWidget);
    expect(find.byKey(key('pipeline-run')).hitTestable(), findsOneWidget);
  });

  testWidgets('what can be done about a recipe or pipeline that is not saved is in reach', (WidgetTester tester) async {
    final engine = _FullDisk();
    final scope = await pumpSmall(tester, engine);
    expect(await scope.prep.create('Orders by region and month', await engine.newRecipeSource('/data/orders.csv')), isTrue);
    expect(await scope.pipelines.create('Nightly load of all orders'), isTrue);
    engine.full = true;
    scope.prep.addStep('distinct');
    scope.pipelines.addActivity('wait');
    for (final (kind, workspace) in <(String, Workspace)>[('recipe', Workspace.prep), ('pipeline', Workspace.pipelines)]) {
      scope.app.setWorkspace(workspace);
      await settle(tester);
      for (final what in <String>['discard', 'export', 'retry']) {
        expect(find.byKey(key('$kind-save-$what')).hitTestable(), findsOneWidget, reason: '$kind: $what');
      }
      expect(find.byTooltip(engine.reason), findsOneWidget, reason: '$kind: the whole reason, also where it does not fit');
      expect(tester.takeException(), isNull);
    }
  });
}
