// Drives the Data Modeler through its screens (taps, typing, dialogs) with the
// real Rust engine, as a person would. Run:
//   xvfb-run -a flutter test integration_test/modeler_ui_test.dart -d linux
// Add --dart-define=HDS_SHOTS=<folder> to also save a screenshot of each step.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/modeler/model_canvas.dart';
import 'package:handu_forge/src/modeler/model_doc.dart';
import 'package:handu_forge/src/rust/frb_generated.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';

const String _shots = String.fromEnvironment('HDS_SHOTS');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  setUpAll(() async {
    await RustLib.init();
    tmp = await Directory.systemTemp.createTemp('hds-modeler-ui-');
  });
  tearDownAll(() async {
    await tmp.delete(recursive: true);
  });

  testWidgets('Data Modeler through the UI: import, edit, relate, check, generate, apply, version', (WidgetTester tester) async {
    tester.view
      ..physicalSize = const Size(1600, 1000)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    Future<void> settle() async {
      // Covers the modeler's validation (250 ms) and autosave (800 ms) delays.
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
    }

    Future<void> shot(String name) async {
      await settle();
      if (_shots.isEmpty) {
        return;
      }
      final view = tester.binding.renderViews.first;
      final layer = view.debugLayer! as OffsetLayer;
      final img = await layer.toImage(Offset.zero & view.size, pixelRatio: 2);
      final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
      Directory(_shots).createSync(recursive: true);
      File('$_shots/$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
    }

    Future<void> pick(Finder dropdown, String item) async {
      await tester.tap(dropdown);
      await settle();
      await tester.tap(find.text(item).last);
      await settle();
    }

    Future<void> type(Finder field, String text) async {
      await tester.tap(field);
      await tester.pump();
      await tester.enterText(field, text);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settle();
    }

    Finder card(String name) => find.byWidgetPredicate((Widget w) => w is EntityCard && w.entity.name == name);

    await tester.pumpWidget(
      HanduForgeApp(
        engine: const BridgeEngine(),
        dataDirOverride: '${tmp.path}/data',
        checkUpdatesOnLaunch: false,
        healthCheckInterval: null,
      ),
    );
    await settle();
    final scope = AppScope.of(tester.element(find.byType(Shell)));
    final engine = scope.engine;
    final conns = scope.connections;
    final modeler = scope.modeler;
    expect(await scope.app.createProject(tmp.path, 'Shop'), isTrue);

    Future<String> sqlite(String name, String path) async {
      await File(path).writeAsBytes(<int>[]);
      final saved = await engine.saveConnection(
        SaveConnectionRequest(
          name: name,
          settings: ConnectionSettingsDto(
            driver: 'sqlite',
            host: '',
            port: 0,
            database: '',
            username: '',
            filePath: path,
            tlsMode: TlsModeDto.disable,
            caCertPath: '',
            clientCertPath: '',
            clientKeyPath: '',
            readOnly: false,
            connectTimeoutSecs: 15,
            queryTimeoutSecs: 0,
            auth: '',
            options: const <OptionDto>[],
          ),
          favorite: false,
          tags: const <String>[],
          description: '',
          passwordAction: PasswordAction.keep,
          passwordStore: 'os',
        ),
      );
      await conns.load();
      expect((await conns.connect(saved.id)).status, ConnectStatus.connected);
      return saved.id;
    }

    final source = await sqlite('Shop database', '${tmp.path}/shop.sqlite');
    await engine.executeOnConnection(
      source,
      null,
      'CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT NOT NULL, email TEXT UNIQUE); '
      'CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER NOT NULL REFERENCES customers(id) ON DELETE CASCADE, '
      'placed_at TEXT NOT NULL, total NUMERIC); '
      'CREATE TABLE products (id INTEGER PRIMARY KEY, title TEXT NOT NULL, price NUMERIC NOT NULL); '
      // No declared foreign key to products: the suggestion step should find it.
      'CREATE TABLE order_items (order_id INTEGER NOT NULL REFERENCES orders(id), product_id INTEGER NOT NULL, '
      'quantity INTEGER NOT NULL, PRIMARY KEY (order_id, product_id)); '
      "INSERT INTO customers VALUES (1, 'Ana', NULL); INSERT INTO orders VALUES (1, 1, '2026-01-05', 12); "
      "INSERT INTO products VALUES (1, 'Lamp', 12), (2, 'Chair', 40); "
      // One of three has no product.
      'INSERT INTO order_items VALUES (1, 1, 1), (1, 2, 1), (1, 3, 1)',
      10,
    );
    final target = await sqlite('Empty target', '${tmp.path}/target.sqlite');

    // 1. Open the workspace from the navigation.
    await tester.tap(find.text('Data modeler').first);
    await shot('01-model-list');
    expect(find.text('Import from database'), findsOneWidget);

    // 2. Import from the connected database.
    await tester.tap(find.text('Import from database'));
    await settle();
    await pick(find.byKey(const ValueKey<String>('target-connection')), 'Shop database');
    await shot('02-import-dialog');
    expect(find.byKey(const ValueKey<String>('import-.order_items')), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Import 4 tables'));
    await shot('02-import-result');
    expect(find.text('Model imported'), findsOneWidget);
    expect(find.textContaining('Imported 4 tables and 2 relationships'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('import-done')));
    await shot('03-imported');
    final m = modeler.model!;
    expect(m.entities.map((EntityDoc e) => e.name).toSet(), <String>{'customers', 'orders', 'products', 'order_items'});
    expect(m.relationships, hasLength(2));
    expect(card('orders'), findsOneWidget);

    // 3. Select a table on the canvas: the inspector shows it.
    await tester.tap(card('orders'));
    await shot('04-table-selected');
    final orders = m.entities.singleWhere((EntityDoc e) => e.name == 'orders').id;
    expect(modeler.selectedEntities, <String>{orders});
    expect(find.byKey(ValueKey<String>('entity-name-$orders')), findsOneWidget);

    // 4. Suggested relationships: order_items.product_id → products.id.
    await tester.tap(find.byTooltip('Suggest relationships'));
    await settle();
    expect(find.text('Suggested relationships'), findsOneWidget);
    final suggestion = find.byWidgetPredicate(
      (Widget w) => w is CheckboxListTile && w.title is Text && ((w.title! as Text).data ?? '').endsWith(' → products.id'),
    );
    expect(suggestion, findsOneWidget);
    await tester.tap(suggestion);
    await settle();
    // The data is only read when asked, and says that one item has no product.
    await tester.tap(find.byKey(const ValueKey<String>('suggestion-check')));
    await settle();
    await pick(find.byKey(const ValueKey<String>('target-connection')), 'Shop database');
    await tester.tap(find.widgetWithText(FilledButton, 'Check'));
    await settle();
    expect(find.textContaining('2 of 3 values looked at are in the parent table'), findsOneWidget);
    await shot('05-suggestions');
    await tester.tap(find.widgetWithText(FilledButton, 'Add 1'));
    await settle();
    expect(modeler.model!.relationships, hasLength(3));

    // 5. Add a table and type its name and a column in the inspector.
    await tester.tap(find.byTooltip('Add table'));
    await settle();
    final reviews = modeler.selectedEntities.single;
    final placed = CardMetrics.rect(modeler.model!.entity(reviews)!);
    for (final e in modeler.model!.entities.where((EntityDoc e) => e.id != reviews)) {
      expect(CardMetrics.rect(e).overlaps(placed), isFalse, reason: 'a new table does not cover ${e.name}');
    }
    await type(find.byKey(ValueKey<String>('entity-name-$reviews')), 'reviews');
    expect(modeler.model!.entity(reviews)!.name, 'reviews');
    final before = modeler.model!.entity(reviews)!.columns.length;
    await tester.tap(find.byKey(const ValueKey<String>('add-column')));
    await settle();
    final stars = modeler.model!.entity(reviews)!.columns.last.id;
    expect(modeler.model!.entity(reviews)!.columns.length, before + 1);
    await type(find.byKey(ValueKey<String>('col-name-$stars')), 'stars');
    await type(find.byKey(ValueKey<String>('col-type-$stars')), 'smallint');
    await tester.tap(find.byKey(ValueKey<String>('col-NN-$stars')));
    await shot('06-new-table');
    final starsDoc = modeler.model!.entity(reviews)!.column(stars)!;
    expect((starsDoc.name, starsDoc.dataType, starsDoc.nullable), ('stars', 'smallint', false));

    // 6. Relate customers (parent) to reviews (child) with the dialog.
    await tester.tap(find.byTooltip('Add relationship'));
    await settle();
    await pick(find.byKey(const ValueKey<String>('rel-parent')), 'customers');
    await pick(find.byKey(const ValueKey<String>('rel-child')), 'reviews');
    await shot('07-add-relationship');
    await tester.tap(find.widgetWithText(FilledButton, 'Add relationship'));
    await settle();
    expect(modeler.model!.relationships, hasLength(4));
    expect(modeler.model!.entity(reviews)!.columns.map((ColumnDoc c) => c.name), contains('customer_id'));
    expect(modeler.errorCount, 0, reason: modeler.issues.map((ModelIssueDto i) => i.message).join('; '));

    // 7. An unsafe type is reported and blocks DDL; undo restores it.
    await tester.tap(card('reviews'));
    await settle();
    await type(find.byKey(ValueKey<String>('col-type-$stars')), 'int; DROP TABLE x');
    expect(modeler.errorCount, greaterThan(0));
    await tester.tap(find.byKey(const ValueKey<String>('issues-toggle')));
    await shot('08-issues');
    await tester.tap(find.byTooltip('Generate DDL'));
    await settle();
    expect(find.text('DDL cannot be generated yet'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('apply-ddl')), findsNothing);
    await shot('09-ddl-blocked');
    await tester.tap(find.widgetWithText(TextButton, 'Close'));
    await settle();
    await tester.tap(find.byTooltip('Undo'));
    await settle();
    expect(modeler.model!.entity(reviews)!.column(stars)!.dataType, 'smallint');
    expect(modeler.errorCount, 0);

    // 8. Generate DDL and apply it to the empty database, after confirming.
    await tester.tap(find.byTooltip('Generate DDL'));
    await settle();
    final ddl = tester.widget<SelectableText>(find.byKey(const ValueKey<String>('ddl-text'))).data!;
    expect(ddl, contains('CREATE TABLE "reviews"'));
    expect(ddl, contains('ON DELETE CASCADE'));
    await shot('10-ddl');
    await tester.tap(find.byKey(const ValueKey<String>('apply-ddl')));
    await settle();
    await pick(find.byKey(const ValueKey<String>('target-connection')), 'Empty target');
    await tester.tap(find.widgetWithText(FilledButton, 'Continue'));
    await settle();
    expect(find.text('Run DDL on Empty target?'), findsOneWidget);
    await shot('11-apply-confirm');
    await tester.tap(find.widgetWithText(FilledButton, 'Run DDL'));
    await shot('12-applied');
    expect(scope.app.notifications.records.first.notice.message, startsWith('DDL applied to Empty target: 5 statements'));
    final back = ModelDoc.fromJson((await engine.reverseEngineerModel(target, 'main', null, 'check')).modelJson);
    expect(back.entities.map((EntityDoc e) => e.name).toSet(), <String>{'customers', 'orders', 'products', 'order_items', 'reviews'});
    expect(back.relationships, hasLength(4));

    // 9. Auto layout, then save and list a version.
    await tester.tap(find.byTooltip('Auto layout'));
    await shot('13-auto-layout');
    final laid = modeler.model!;
    for (final r in laid.relationships) {
      final route = relationshipRoute(laid, r);
      for (final e in laid.entities) {
        final card = e.id == r.parent || e.id == r.child ? CardMetrics.rect(e).deflate(1) : CardMetrics.rect(e);
        for (var i = 0; i + 1 < route.length; i++) {
          expect(Rect.fromPoints(route[i], route[i + 1]).overlaps(card), isFalse, reason: 'the line ${r.id} runs behind ${e.name}');
        }
      }
    }
    await tester.tap(find.byTooltip('Versions'));
    await settle();
    await tester.tap(find.text('Save version…'));
    await settle();
    await tester.enterText(find.byType(TextField).last, 'first draft');
    await tester.tap(find.widgetWithText(FilledButton, 'Save version'));
    await settle();
    await tester.tap(find.byTooltip('Versions'));
    await shot('14-versions');
    expect(find.text('first draft'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Close'));
    await settle();

    // 10. Read the database again: what it would remove is named first.
    await engine.executeOnConnection(
      source,
      null,
      'ALTER TABLE products DROP COLUMN price; ALTER TABLE products ADD COLUMN sku TEXT; '
      // The same table without its foreign key to orders.
      'CREATE TABLE items (order_id INTEGER NOT NULL, product_id INTEGER NOT NULL, quantity INTEGER NOT NULL, '
      'PRIMARY KEY (order_id, product_id)); '
      'INSERT INTO items SELECT order_id, product_id, quantity FROM order_items; '
      'DROP TABLE order_items; ALTER TABLE items RENAME TO order_items',
      10,
    );
    modeler.edit((ModelDoc m) {
      final p = m.entities.singleWhere((EntityDoc e) => e.name == 'products');
      p.setPart('indexes', null, <String, Object?>{
        'name': 'ix_title',
        'columns': <Object?>[p.columns.singleWhere((ColumnDoc c) => c.name == 'title').id],
      });
    });
    await settle();
    final old = modeler.model!.toJson();
    await tester.tap(find.byTooltip('More'));
    await settle();
    await tester.tap(find.text('Refresh from database…'));
    await settle();
    await pick(find.byKey(const ValueKey<String>('target-connection')), 'Shop database');
    await tester.tap(find.widgetWithText(FilledButton, 'Read 4 tables'));
    await shot('15-refresh');
    expect(find.text('Columns that are removed from the model'), findsOneWidget);
    expect(find.text('products.price'), findsOneWidget);
    expect(find.text('Relationships that are removed from the model'), findsOneWidget);
    expect(find.text('order_items → orders'), findsOneWidget);
    expect(find.text('products: index ix_title (title)'), findsOneWidget);
    expect(find.textContaining('unique key'), findsNothing, reason: 'the unique e-mail address is still in the database');
    expect(find.text('reviews'), findsWidgets);
    expect(modeler.model!.toJson(), old, reason: 'nothing changes before it is told to');
    await tester.tap(find.byKey(const ValueKey<String>('import-apply')));
    await settle();
    final products = modeler.model!.entities.singleWhere((EntityDoc e) => e.name == 'products');
    expect(products.columns.map((ColumnDoc c) => c.name), <String>['id', 'title', 'sku']);
    expect(modeler.model!.entity(reviews)!.name, 'reviews', reason: 'a table only the model has stays');
    expect(modeler.model!.relationships, hasLength(3), reason: 'the suggested one to products and the one drawn by hand stay');
    expect(modeler.errorCount, 0, reason: modeler.issues.map((ModelIssueDto i) => i.message).join('; '));

    // 11. Fields that only format 2 has, and a check, go through the engine.
    modeler.selectEntity(reviews);
    await settle();
    final key = modeler.model!.entity(reviews)!.columns.first.id;
    Finder list() => find.descendant(of: find.byType(CustomScrollView), matching: find.byType(Scrollable)).first;
    Future<void> reveal(Finder f) async {
      await tester.scrollUntilVisible(f, 120, scrollable: list());
      await settle();
    }

    await reveal(find.byKey(ValueKey<String>('col-more-$key')));
    await tester.tap(find.byKey(ValueKey<String>('col-more-$key')));
    await settle();
    await reveal(find.byKey(ValueKey<String>('col-identity-$key')));
    await pick(
      find.descendant(of: find.byKey(ValueKey<String>('col-identity-$key')), matching: find.byType(DropdownButton<String>)),
      'By the database, unless a value is given',
    );
    await reveal(find.byKey(const ValueKey<String>('add-check')));
    await tester.tap(find.byKey(const ValueKey<String>('add-check')));
    await settle();
    await tester.enterText(find.byKey(const ValueKey<String>('check-expression')), 'stars BETWEEN 1 AND 5');
    await settle();
    await tester.tap(find.byKey(const ValueKey<String>('check-save')));
    await shot('16-keys-and-checks');
    expect(modeler.errorCount, 0, reason: modeler.issues.map((ModelIssueDto i) => i.message).join('; '));
    final written = (await engine.generateModelDdl(modeler.model!.toJson())).ddl;
    expect(written, contains('AUTOINCREMENT'));
    expect(written, contains('stars BETWEEN 1 AND 5'));

    // 12. Another database: the types are converted, and undo brings them back.
    modeler.clearSelection();
    await settle();
    await pick(
      find.descendant(of: find.byKey(const ValueKey<String>('model-dialect')), matching: find.byType(DropdownButton<String>)),
      'PostgreSQL',
    );
    await shot('17-convert');
    if (find.byKey(const ValueKey<String>('convert-apply')).evaluate().isNotEmpty) {
      await tester.tap(find.byKey(const ValueKey<String>('convert-apply')));
      await settle();
    }
    expect(modeler.model!.dialect, 'postgres');
    expect((await engine.generateModelDdl(modeler.model!.toJson())).ddl, contains('GENERATED BY DEFAULT AS IDENTITY'));
    await tester.tap(find.byTooltip('Undo'));
    await settle();
    expect(modeler.model!.dialect, 'sqlite');

    // 13. As text for other tools.
    await tester.tap(find.byTooltip('More'));
    await settle();
    await tester.tap(find.text('Export as text…'));
    await settle();
    await pick(find.byKey(const ValueKey<String>('export-format')), 'Mermaid diagram');
    await shot('18-export');
    expect(tester.widget<SelectableText>(find.byKey(const ValueKey<String>('export-preview'))).data, startsWith('erDiagram'));
    await tester.tap(find.widgetWithText(TextButton, 'Close'));
    await settle();
    final dictionary = File('${tmp.path}/shop.md');
    expect(await modeler.exportTextFile('markdown_dictionary', dictionary.path), isTrue);
    expect(dictionary.readAsStringSync(), contains('reviews'));

    // 14. Back to the list: the model is saved in the project.
    await tester.tap(find.byTooltip('All models'));
    await shot('19-model-list');
    expect(modeler.model, isNull);
    expect(find.textContaining('Shop database'), findsWidgets);
    final file = File('${tmp.path}/Shop.hdw/models/${m.id}.hdm.json');
    expect(ModelDoc.fromJson(file.readAsStringSync()).entities.map((EntityDoc e) => e.name), contains('reviews'));

    // 15. Import a model file: a copy with its own id is stored and opened.
    final shared = '${tmp.path}/shared.hdm.json';
    await engine.exportModelFile(file.readAsStringSync(), shared);
    final models = Directory('${tmp.path}/Shop.hdw/models');
    List<String> stored() => <String>[for (final f in models.listSync().whereType<File>()) f.uri.pathSegments.last]..sort();
    expect(await modeler.importFile(shared), isTrue);
    await shot('20-imported-file');
    final copy = modeler.model!;
    expect(copy.id, isNot(m.id));
    expect(copy.entities, hasLength(5));
    expect(card('reviews'), findsOneWidget);
    expect(stored(), containsAll(<String>['${m.id}.hdm.json', '${copy.id}.hdm.json']));

    // A file that is no data model is refused and leaves nothing behind.
    final kept = stored();
    final broken = File('${tmp.path}/broken.json')..writeAsStringSync('{"name": "not a model"}');
    expect(await modeler.importFile(broken.path), isFalse);
    await settle();
    expect(stored(), kept);
    expect(modeler.model!.id, copy.id, reason: 'the open model stays open');
    expect(scope.app.notifications.records.first.notice.isError, isTrue);

    await conns.disconnect(source);
    await conns.disconnect(target);
    await scope.app.closeProject();
    await settle();
  });
}
