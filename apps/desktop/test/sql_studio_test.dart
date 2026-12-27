import 'dart:async';

import 'package:code_editor/code_editor.dart';
import 'package:design_system/design_system.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:handu_forge/src/sql_studio/sql_code_editor.dart';
import 'package:handu_forge/src/sql_studio/sql_studio_controller.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sql_editor/sql_editor.dart';

import 'package:handu_forge/src/explorer/explorer_tabs.dart' show ExportCancelled;
import 'package:handu_forge/src/platform/file_dialogs.dart';

import 'app_test.dart' show FakeDialogs;
import 'connections_test.dart' show request;
import 'fake_engine.dart';

Future<AppScope> pumpStudio(
  WidgetTester tester,
  FakeEngine engine, {
  bool project = true,
  FileDialogs dialogs = const FileDialogs(),
}) async {
  tester.view.physicalSize = const Size(1600, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, healthCheckInterval: null, dialogs: dialogs));
  await tester.pumpAndSettle();
  final scope = AppScope.of(tester.element(find.byType(Shell)));
  if (project) {
    await scope.app.createProject('/home/projects', 'Demo');
  }
  scope.app.setWorkspace(Workspace.sqlStudio);
  await tester.pumpAndSettle();
  return scope;
}

/// An engine that describes the SQL of its `postgres` driver in another way:
/// what SQL Studio does must follow the description, not the name.
class DescribedEngine extends FakeEngine {
  DescribedEngine(this.sql);

  final DriverSqlDto sql;

  @override
  Future<List<DriverInfoDto>> listDrivers() async => <DriverInfoDto>[
    for (final d in FakeEngine.drivers)
      if (d.token != 'postgres')
        d
      else
        DriverInfoDto(
          token: d.token,
          label: 'Some database',
          fileBased: d.fileBased,
          defaultPort: d.defaultPort,
          capabilities: d.capabilities,
          category: d.category,
          aliases: d.aliases,
          summary: d.summary,
          fields: d.fields,
          authMethods: d.authMethods,
          tlsModes: d.tlsModes,
          caHint: d.caHint,
          sql: sql,
          modeling: d.modeling,
          readOnly: d.readOnly,
          support: d.support,
          notes: d.notes,
        ),
  ];
}

/// A tab on an open connection of [engine].
Future<(AppScope, SqlStudioTab)> pumpConnected(WidgetTester tester, FakeEngine engine) async {
  final scope = await pumpStudio(tester, engine);
  final profile = await scope.connections.save(request('Warehouse', password: 'secret'));
  await scope.connections.connect(profile!.id);
  final tab = scope.sqlStudio.newTab(target: ConnectionTarget(profile.id));
  await tester.pumpAndSettle();
  return (scope, tab);
}

/// Put [text] in the active tab's editor with the cursor at [cursor] (or the end).
Future<SqlStudioTab> typeSql(WidgetTester tester, AppScope scope, String text, {int? cursor}) async {
  final tab = scope.sqlStudio.active!;
  tab.editor.value = TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: cursor ?? text.length),
  );
  await tester.pumpAndSettle();
  return tab;
}

/// Simulate typing one character at the cursor, as a keystroke would.
Future<void> typeChar(WidgetTester tester, SqlStudioTab tab, String ch) async {
  final v = tab.editor.value;
  final at = v.selection.baseOffset;
  tab.editor.value = TextEditingValue(
    text: v.text.replaceRange(at, at, ch),
    selection: TextSelection.collapsed(offset: at + ch.length),
  );
  await tester.pumpAndSettle();
}

Future<void> ctrl(WidgetTester tester, LogicalKeyboardKey key, {bool shift = false}) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  if (shift) {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  }
  await tester.sendKeyEvent(key);
  if (shift) {
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  }
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle();
}

List<String> sqlCalls(FakeEngine e) => e.calls.where((String c) => c.startsWith('sql:')).toList();

void main() {
  testWidgets('starts empty and opens a query tab from the empty state', (WidgetTester tester) async {
    final scope = await pumpStudio(tester, FakeEngine());
    expect(find.text('SQL Studio'), findsWidgets, reason: 'listed in navigation');
    expect(find.text('No query open'), findsOneWidget);
    await tester.tap(find.text('New query'));
    await tester.pumpAndSettle();
    expect(scope.sqlStudio.tabs, hasLength(1));
    expect(find.byType(SqlCodeEditor), findsOneWidget);
    expect(find.text('DuckDB, local files only'), findsOneWidget);
    expect(find.text('No results yet'), findsOneWidget);
  });

  testWidgets('Ctrl+Enter runs the statement at the cursor; Ctrl+Shift+Enter runs them all', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine);
    scope.sqlStudio.newTab();
    await tester.pumpAndSettle();
    const sql = 'SELECT 1;\nSELECT 2;\nSELECT 3';
    await typeSql(tester, scope, sql, cursor: sql.indexOf('2'));
    await tester.tap(find.byType(SqlCodeEditor));
    await tester.pumpAndSettle();
    scope.sqlStudio.active!.editor.selection = TextSelection.collapsed(offset: sql.indexOf('2'));
    await ctrl(tester, LogicalKeyboardKey.enter);
    expect(sqlCalls(engine), <String>['sql:SELECT 2']);
    expect(find.text('answer'), findsOneWidget, reason: 'the result grid');
    expect(find.text('1 row'), findsOneWidget);

    engine.calls.clear();
    await ctrl(tester, LogicalKeyboardKey.enter, shift: true);
    expect(sqlCalls(engine), <String>['sql:SELECT 1', 'sql:SELECT 2', 'sql:SELECT 3']);
    final tab = scope.sqlStudio.active!;
    expect(tab.runs.map((StatementRun r) => r.status), everyElement(StatementStatus.ok));
    expect(find.text('3 of 3 statements succeeded'), findsOneWidget);
    // One result per statement, each selectable.
    await tester.tap(find.text('SELECT 1').last);
    await tester.pumpAndSettle();
    expect(tab.activeRun, 0);
  });

  testWidgets('the editor numbers its lines in a gutter', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine);
    scope.sqlStudio.newTab(sql: 'SELECT 1;\nSELECT 2;\nSELECT 3;');
    await tester.pumpAndSettle();
    final gutter = find.byType(CodeGutter);
    expect(gutter, findsOneWidget);
    // One painted number per line.
    expect(
      gutter,
      paints
        ..paragraph()
        ..paragraph()
        ..paragraph(),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a click on a line number selects the line to run it', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine);
    final tab = scope.sqlStudio.newTab(sql: 'SELECT 1;\nSELECT 2;\nSELECT 3;');
    await tester.pumpAndSettle();
    final field = tester.state<EditableTextState>(find.descendant(of: find.byType(SqlCodeEditor), matching: find.byType(EditableText)));
    final line = field.renderEditable.getLocalRectForCaret(const TextPosition(offset: 10));
    final y = field.renderEditable.localToGlobal(line.center).dy;
    await tester.tapAt(Offset(tester.getCenter(find.byType(CodeGutter)).dx, y), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(tab.editor.selection.textInside(tab.editor.text), 'SELECT 2;\n');
    expect(field.widget.focusNode.hasFocus, isTrue);
    await ctrl(tester, LogicalKeyboardKey.enter);
    expect(sqlCalls(engine), <String>['sql:SELECT 2']);
  });

  testWidgets('a selection runs only the selected statements', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine);
    scope.sqlStudio.newTab();
    await tester.pumpAndSettle();
    const sql = 'SELECT 1; SELECT 2; SELECT 3';
    final tab = await typeSql(tester, scope, sql);
    tab.editor.selection = TextSelection(baseOffset: sql.indexOf('SELECT 2'), extentOffset: sql.length);
    await tab.run();
    expect(sqlCalls(engine), <String>['sql:SELECT 2', 'sql:SELECT 3']);
    expect(tab.runs.map((StatementRun r) => r.offset), <int>[sql.indexOf('SELECT 2'), sql.indexOf('SELECT 3')]);
  });

  testWidgets('the first error stops the script and later statements are not run', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine);
    final tab = scope.sqlStudio.newTab(sql: 'SELECT 1; SELECT boom; SELECT 3');
    await tab.run(RunScope.script);
    await tester.pumpAndSettle();
    expect(sqlCalls(engine), <String>['sql:SELECT 1', 'sql:SELECT boom']);
    expect(tab.runs.map((StatementRun r) => r.status), <StatementStatus>[
      StatementStatus.ok,
      StatementStatus.error,
      StatementStatus.skipped,
    ]);
    expect(tab.activeRun, 1, reason: 'the failure is shown');
    expect(find.textContaining('syntax error at or near "boom"'), findsOneWidget);
    await tester.tap(find.text('SELECT 3').last);
    await tester.pumpAndSettle();
    expect(find.text('Not run'), findsOneWidget);
  });

  testWidgets('cancel stops the running statement and skips the rest', (WidgetTester tester) async {
    final engine = FakeEngine()..sqlGate = Completer<void>();
    final scope = await pumpStudio(tester, engine);
    final tab = scope.sqlStudio.newTab(sql: 'SELECT 1; SELECT 2');
    await tester.pumpAndSettle();
    final run = tab.run(RunScope.script);
    await tester.pump();
    expect(tab.running, isTrue);
    expect(find.text('Running statement 1 of 2'), findsOneWidget);
    await tester.tap(find.byTooltip('Cancel (Esc)'));
    await tester.pump();
    expect(engine.calls, contains('cancelSql:${tab.localSession}'));
    engine.sqlGate!.complete();
    await run;
    await tester.pumpAndSettle();
    expect(sqlCalls(engine), <String>['sql:SELECT 1']);
    expect(tab.runs.last.status, StatementStatus.skipped);
    expect(tab.running, isFalse);
  });

  testWidgets('runs on an open connection, shows affected rows and plans', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine);
    final profile = await scope.connections.save(request('Warehouse', password: 'secret'));
    await scope.connections.connect(profile!.id);
    final tab = scope.sqlStudio.newTab();
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('sql-target')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Warehouse').last);
    await tester.pumpAndSettle();
    expect(tab.target, ConnectionTarget(profile.id));
    expect(find.text('app on PostgreSQL'), findsOneWidget);

    // A statement that changes a server database is confirmed first.
    final sent = engine.executed.length;
    await typeSql(tester, scope, 'UPDATE users SET active = true');
    unawaited(tab.run());
    await tester.pumpAndSettle();
    expect(find.text('Change the database?'), findsOneWidget);
    expect(find.textContaining('include UPDATE'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(engine.executed, hasLength(sent), reason: 'cancelled: nothing is sent');
    unawaited(tab.run());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Run').last);
    await tester.pumpAndSettle();
    expect(engine.executed.last, (profile.id, 'app', 'UPDATE users SET active = true'));
    expect(find.text('2 rows affected'), findsOneWidget);
    expect(engine.history.first.target, profile.id, reason: 'history records the connection');

    await typeSql(tester, scope, 'SELECT * FROM users');
    await tester.tap(find.byType(SqlCodeEditor));
    await tester.pumpAndSettle();
    await ctrl(tester, LogicalKeyboardKey.keyE);
    expect(engine.executed.last.$3, 'EXPLAIN SELECT * FROM users');
    expect(find.text('Plan'), findsOneWidget);

    // A statement without a plan is refused before anything is sent.
    final before = engine.executed.length;
    await typeSql(tester, scope, 'DROP TABLE users');
    await tab.explain();
    await tester.pumpAndSettle();
    expect(engine.executed, hasLength(before));
    expect(scope.app.notifications.records.first.notice.message, contains('There is no plan for this statement'));
  });

  testWidgets('a change hidden behind a comment that ends at a carriage return is still confirmed', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine);
    final profile = await scope.connections.save(request('Warehouse', password: 'secret'));
    await scope.connections.connect(profile!.id);
    final tab = scope.sqlStudio.newTab(target: ConnectionTarget(profile.id));
    await tester.pumpAndSettle();
    final sent = engine.executed.length;
    // DuckDB and PostgreSQL end a -- comment at a carriage return: the DROP is code.
    await typeSql(tester, scope, 'SELECT count(*) FROM orders -- totals\r; DROP TABLE orders');
    unawaited(tab.run(RunScope.script));
    await tester.pumpAndSettle();
    expect(find.text('Change the database?'), findsOneWidget);
    expect(find.textContaining('include DROP'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(engine.executed, hasLength(sent), reason: 'cancelled: nothing is sent');

    // A change that only the engine's reading finds (here a MySQL backslash
    // escape ends the string later than the editor thinks) is confirmed too.
    const hidden = r"SELECT 'x\''; DELETE FROM orders; -- '";
    engine.destructiveKinds[hidden] = <String>['DELETE'];
    await typeSql(tester, scope, hidden);
    expect(tab.statementsFor(RunScope.script).map(((String, int) s) => s.$1).toList(), <String>[hidden]);
    unawaited(tab.run(RunScope.script));
    await tester.pumpAndSettle();
    expect(find.text('Change the database?'), findsOneWidget);
    expect(find.textContaining('include DELETE'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(engine.executed, hasLength(sent));

    // A plain read runs without a question.
    await typeSql(tester, scope, 'SELECT 1');
    await tab.run();
    await tester.pumpAndSettle();
    expect(find.text('Change the database?'), findsNothing);
    expect(engine.executed.last.$3, 'SELECT 1');
  });

  testWidgets('exports the full result of a connection query as CSV or JSON Lines, and can cancel', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine, dialogs: FakeDialogs('/out/users.jsonl'));
    final profile = await scope.connections.save(request('Warehouse', password: 'secret'));
    await scope.connections.connect(profile!.id);
    final tab = scope.sqlStudio.newTab(target: ConnectionTarget(profile.id), sql: 'SELECT * FROM users');
    await tester.pumpAndSettle();
    expect(tab.exportableSql, isNull, reason: 'nothing has run yet');
    await tab.run();
    await tester.pumpAndSettle();
    expect(tab.exportableSql, 'SELECT * FROM users');

    await tester.tap(find.byTooltip('Export the full result: runs this query again on the connection, without the row limit'));
    await tester.pumpAndSettle();
    expect(find.text('Export as CSV…'), findsOneWidget);
    expect(find.text('Export as Parquet…'), findsNothing, reason: 'Parquet needs typed columns');
    await tester.tap(find.text('Export as JSON Lines…'));
    await tester.pumpAndSettle();
    expect(engine.calls, contains('exportConnection:${profile.id}:app:SELECT * FROM users:/out/users.jsonl:jsonLines:false'));
    expect(scope.app.notifications.records.first.notice.message, 'Exported 7 rows to /out/users.jsonl');

    // A new session did not give these results: the button says so at once.
    await scope.connections.reconnect(profile.id);
    await tester.pumpAndSettle();
    expect(
      find.byTooltip('These results came from another connection or an earlier session. Run the query again to export it.'),
      findsOneWidget,
    );
    await tab.run();
    await tester.pumpAndSettle();

    // Cancelling interrupts the connection's work, and the export reports it.
    engine
      ..exportGate = Completer<void>()
      ..exportError = Exception('the query was cancelled');
    final pending = tab.export('/out/again.csv', ExportFormatDto.csv, overwrite: false);
    await tester.pump();
    expect(tab.exporting, isTrue);
    await tab.cancelExport();
    expect(engine.calls.last, 'cancelConnectionWork:${profile.id}');
    engine.exportGate!.complete();
    await expectLater(pending, throwsA(isA<ExportCancelled>()));
    await tester.pumpAndSettle();
    expect(tab.exporting, isFalse);

    // Once the connection closes there is nothing to export from.
    await scope.connections.disconnect(profile.id);
    await tester.pumpAndSettle();
    expect(tab.exportableSql, isNull);
  });

  testWidgets('a tab on a closed connection says so and cannot run', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine);
    final profile = await scope.connections.save(request('Warehouse', password: 'secret'));
    await scope.connections.connect(profile!.id);
    final tab = scope.sqlStudio.newTab(target: ConnectionTarget(profile.id), sql: 'SELECT 1');
    await tester.pumpAndSettle();
    await scope.connections.disconnect(profile.id);
    await tester.pumpAndSettle();
    expect(find.textContaining('Warehouse is not open'), findsOneWidget);
    final runAll = tester.widget<ToolbarButton>(
      find.byWidgetPredicate((Widget w) => w is ToolbarButton && (w.tooltip ?? '').startsWith('Run all statements')),
    );
    expect(runAll.onPressed, isNull);
    await tab.run();
    expect(engine.executed, isEmpty);
  });

  testWidgets('signature help follows the argument under the cursor and closes with Esc', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine);
    scope.sqlStudio.newTab();
    await tester.pumpAndSettle();
    final editor = tester.state<SqlCodeEditorState>(find.byType(SqlCodeEditor));
    final hint = find.byKey(const ValueKey<String>('sql-signature'));

    await typeSql(tester, scope, 'SELECT replace(name, ');
    expect(hint, findsOneWidget);
    expect(editor.signature!.best.label, 'replace(text, from, to) → text');
    expect(editor.signature!.activeParameter, 1);
    expect(find.descendant(of: hint, matching: find.textContaining('replace(text, from, to)', findRichText: true)), findsOneWidget);

    // DuckDB-specific functions are known on Local DuckDB.
    await typeSql(tester, scope, "SELECT strftime(ts, '%Y'");
    expect(editor.signature!.best.parameters, <String>['timestamp', 'format']);

    // Escape dismisses it for this call; it comes back for the next one.
    await tester.tap(find.byType(SqlCodeEditor));
    await typeSql(tester, scope, 'SELECT lower(');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(hint, findsNothing);
    await typeChar(tester, scope.sqlStudio.active!, 'x');
    expect(hint, findsNothing, reason: 'still in the dismissed call');
    await typeSql(tester, scope, 'SELECT lower(x), upper(');
    expect(editor.signature!.name, 'upper');

    // Leaving the call hides it.
    await typeSql(tester, scope, 'SELECT upper(x) ');
    expect(hint, findsNothing);
  });

  testWidgets('signature help includes PostgreSQL functions from the connection', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine);
    final profile = await scope.connections.save(request('Warehouse', password: 'secret'));
    await scope.connections.connect(profile!.id);
    final tab = scope.sqlStudio.newTab(target: ConnectionTarget(profile.id));
    await tester.pumpAndSettle();
    await tab.loadCatalog();
    await tester.pumpAndSettle();
    expect(tab.catalog.functions.single.parameters, <String>['user_id integer', 'at timestamp with time zone']);
    await typeSql(tester, scope, 'SELECT touch(42, ');
    final editor = tester.state<SqlCodeEditorState>(find.byType(SqlCodeEditor));
    expect(editor.signature!.best.name, 'touch');
    expect(editor.signature!.activeParameter, 1);
    // PostgreSQL built-ins too, and not those of other engines.
    await typeSql(tester, scope, 'SELECT date_trunc(');
    expect(editor.signature, isNotNull);
    await typeSql(tester, scope, 'SELECT date_format(');
    expect(editor.signature, isNull);
  });

  testWidgets('dialect, quotes, functions and plans follow what the engine says of the driver', (WidgetTester tester) async {
    final engine = DescribedEngine(
      const DriverSqlDto(lexer: 'mysql', identOpen: '`', identClose: '`', explain: false, routineArguments: false),
    );
    final (scope, tab) = await pumpConnected(tester, engine);
    expect(tab.driver, 'postgres');
    expect(tab.dialect, SqlDialect.mysql);
    expect(tab.editor.dialect, SqlDialect.mysql);
    expect(tab.quoteStyle, SqlIdentifierQuote.backtick);
    expect(tab.catalog.relations, isNotEmpty);
    expect(tab.catalog.functions, isEmpty, reason: 'the detail of a routine is not its arguments here');
    expect(find.text('app on Some database'), findsOneWidget);

    // Built-in functions are those of that SQL.
    await typeSql(tester, scope, 'SELECT date_format(');
    final editor = tester.state<SqlCodeEditorState>(find.byType(SqlCodeEditor));
    expect(editor.signature, isNotNull);

    // No plans: the button is off and the shortcut says why.
    final explain = find.byWidgetPredicate((Widget w) => w is ToolbarButton && w.label == 'Explain');
    expect(tester.widget<ToolbarButton>(explain).onPressed, isNull);
    await typeSql(tester, scope, 'SELECT * FROM users');
    final sent = engine.executed.length;
    await tab.explain();
    expect(engine.executed, hasLength(sent));
    expect(scope.app.notifications.records.first.notice.message, contains('Some database'));
  });

  testWidgets('a lexer this version does not know is read with the general rules', (WidgetTester tester) async {
    final engine = DescribedEngine(
      const DriverSqlDto(lexer: 'newer', identOpen: '"', identClose: '"', explain: true, routineArguments: false),
    );
    final (_, tab) = await pumpConnected(tester, engine);
    expect(tab.dialect, SqlDialect.generic);
    expect(tab.quoteStyle, SqlIdentifierQuote.doubleQuote);
    expect(tab.canExplain, isTrue);
  });

  testWidgets('a completion can be picked with the mouse', (WidgetTester tester) async {
    final scope = await pumpStudio(tester, FakeEngine());
    scope.sqlStudio.newTab();
    await tester.pumpAndSettle();
    await tester.tap(find.byType(SqlCodeEditor));
    final tab = await typeSql(tester, scope, 'SELECT * FROM t');
    await typeChar(tester, tab, 'r');
    // A real click lasts longer than a frame.
    final press = await tester.startGesture(tester.getCenter(find.text('trips')), kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 50));
    await press.up();
    await tester.pumpAndSettle();
    expect(tab.editor.text, 'SELECT * FROM trips');
    expect(find.byKey(const ValueKey<String>('sql-completion')), findsNothing);
    // The cursor stays in the editor, to write on.
    expect(
      tester.widget<TextField>(find.descendant(of: find.byType(SqlCodeEditor), matching: find.byType(TextField))).focusNode!.hasFocus,
      isTrue,
    );
  });

  testWidgets('the completion list stays at the cursor and never covers its line', (WidgetTester tester) async {
    final scope = await pumpStudio(tester, FakeEngine());
    scope.sqlStudio.newTab();
    await tester.pumpAndSettle();
    for (final (lines, below) in const <(int, bool)>[(0, true), (5, true), (10, false)]) {
      final tab = await typeSql(tester, scope, "${'-- note\n' * lines}SELECT * FROM t");
      await typeChar(tester, tab, 'r');
      final list = tester.getRect(find.byKey(const ValueKey<String>('sql-completion')));
      final field = tester.state<EditableTextState>(find.descendant(of: find.byType(SqlCodeEditor), matching: find.byType(EditableText)));
      final caret = field.renderEditable.getLocalRectForCaret(tab.editor.selection.base);
      final line = field.renderEditable.localToGlobal(caret.topLeft) & caret.size;
      final gap = below ? list.top - line.bottom : line.top - list.bottom;
      expect(gap, inInclusiveRange(0, 4), reason: 'after $lines lines, ${below ? 'below' : 'above'} the cursor: $list, $line');
      expect(tester.getRect(find.byType(SqlCodeEditor)).expandToInclude(list), tester.getRect(find.byType(SqlCodeEditor)));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
    }
  });

  testWidgets('completion offers catalog names, accepts with Enter and closes with Esc', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine);
    scope.sqlStudio.newTab();
    await tester.pumpAndSettle();
    expect(engine.calls, contains('catalog:${scope.sqlStudio.active!.localSession}'));
    final tab = await typeSql(tester, scope, 'SELECT * FROM t');
    await tester.tap(find.byType(SqlCodeEditor));
    tab.editor.selection = const TextSelection.collapsed(offset: 15);
    await tester.pumpAndSettle();
    await typeChar(tester, tab, 'r');
    expect(find.byKey(const ValueKey<String>('sql-completion')), findsOneWidget);
    expect(find.text('trips'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tab.editor.text, 'SELECT * FROM trips');
    expect(find.byKey(const ValueKey<String>('sql-completion')), findsNothing);

    // Columns of the statement's relations, after an alias.
    await typeSql(tester, scope, 'SELECT  FROM trips t', cursor: 7);
    await typeChar(tester, tab, 't');
    await typeChar(tester, tab, '.');
    expect(find.text('fare'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(tab.editor.text, 'SELECT t.id FROM trips t', reason: 'fare, then id: Down picks the second');

    // Ctrl+Space opens it with nothing typed; Esc closes it.
    await typeSql(tester, scope, 'SELECT * FROM ');
    await ctrl(tester, LogicalKeyboardKey.space);
    expect(find.byKey(const ValueKey<String>('sql-completion')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('sql-completion')), findsNothing);
  });

  testWidgets('connection completion loads columns when they are needed', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine);
    final profile = await scope.connections.save(request('Warehouse', password: 'secret'));
    await scope.connections.connect(profile!.id);
    final tab = scope.sqlStudio.newTab(target: ConnectionTarget(profile.id));
    await tester.pumpAndSettle();
    expect(tab.catalog.relations.map((r) => r.name), <String>['users', 'active_users'], reason: 'relations only, not functions');
    await typeSql(tester, scope, 'SELECT  FROM users u', cursor: 7);
    await tester.tap(find.byType(SqlCodeEditor));
    tab.editor.selection = const TextSelection.collapsed(offset: 7);
    await typeChar(tester, tab, 'u');
    await typeChar(tester, tab, '.');
    expect(engine.calls, contains('describe:app.public.users'));
    expect(find.text('email'), findsOneWidget);
  });

  testWidgets('a catalog reload asked for during a load is not lost', (WidgetTester tester) async {
    final engine = FakeEngine()..catalogGate = Completer<void>();
    final scope = await pumpStudio(tester, engine);
    final tab = scope.sqlStudio.newTab();
    await tester.pump();
    expect(tab.catalogLoading, isTrue);
    // DDL ran while the first load was in flight: a second load must follow.
    engine.extraCatalog.add(const CatalogColumnDto(schema: 'main', table: 'zones', column: 'name', dataType: 'VARCHAR'));
    final second = tab.loadCatalog();
    engine.catalogGate!.complete();
    await second;
    await tester.pumpAndSettle();
    expect(engine.calls.where((String c) => c.startsWith('catalog:')), hasLength(2));
    expect(tab.catalog.resolve(null, 'zones'), isNotNull);
    expect(tab.catalogLoading, isFalse);
  });

  testWidgets('format rewrites the layout only', (WidgetTester tester) async {
    final scope = await pumpStudio(tester, FakeEngine());
    final tab = scope.sqlStudio.newTab(sql: "select a, b from t where x = 'select' and y = 2");
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Format (Ctrl+Shift+F)'));
    await tester.pumpAndSettle();
    expect(tab.editor.text, "SELECT\n  a,\n  b\nFROM t\nWHERE x = 'select'\n  AND y = 2");
  });

  testWidgets('saves to the project, tracks changes and lists saved queries', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine);
    final tab = scope.sqlStudio.newTab(sql: 'SELECT 42');
    await tester.pumpAndSettle();
    expect(tab.dirty, isTrue);
    await tester.tap(find.byTooltip('Save to project (Ctrl+S)'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'Answer');
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    expect(engine.saved.single.name, 'Answer');
    expect(engine.saved.single.target, localDuckDbTarget);
    expect(tab.title, 'Answer');
    expect(tab.dirty, isFalse);
    expect(find.text('Answer'), findsWidgets, reason: 'tab and saved list');

    await typeSql(tester, scope, 'SELECT 43');
    expect(tab.dirty, isTrue);
    await tester.tap(find.byType(SqlCodeEditor));
    await ctrl(tester, LogicalKeyboardKey.keyS);
    expect(engine.saved.single.sql, 'SELECT 43');
    expect(tab.dirty, isFalse);

    // Opening the saved query again focuses its tab instead of a copy.
    await tester.tap(find.widgetWithText(HdsPressable, 'Answer').first);
    await tester.pumpAndSettle();
    expect(scope.sqlStudio.tabs, hasLength(1));

    // Delete asks first.
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete…'));
    await tester.pumpAndSettle();
    expect(find.text('Delete "Answer"?'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(engine.saved, isEmpty);
    expect(tab.savedQueryId, isNull);
  });

  testWidgets('closing a tab with unsaved text asks first', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine);
    final tab = scope.sqlStudio.newTab(sql: 'SELECT 1');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Close tab'));
    await tester.pumpAndSettle();
    expect(find.textContaining('This query is not saved'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(scope.sqlStudio.tabs, hasLength(1));
    await tester.tap(find.byTooltip('Close tab'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Close'));
    await tester.pumpAndSettle();
    expect(scope.sqlStudio.tabs, isEmpty);
    expect(engine.calls, contains('closeSqlSession:${tab.localSession}'));
  });

  testWidgets('Ctrl+Tab cycles tabs, drag order is kept, and closing several asks once', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine);
    final ctl = scope.sqlStudio;
    final a = ctl.newTab(sql: 'SELECT 1');
    final b = ctl.newTab();
    final c = ctl.newTab(sql: 'SELECT 3');
    await tester.pumpAndSettle();
    expect(ctl.active, c);
    await ctrl(tester, LogicalKeyboardKey.tab);
    expect(ctl.active, a, reason: 'wraps around');
    await ctrl(tester, LogicalKeyboardKey.tab, shift: true);
    expect(ctl.active, c);

    ctl.moveTab(2, 0);
    await tester.pumpAndSettle();
    expect(ctl.tabs, <SqlStudioTab>[c, a, b]);
    expect(ctl.active, c, reason: 'the moved tab stays active');

    // Close others on b: a and c have unsaved text, so one question covers both.
    await tester.tap(find.text(b.title), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Close others'));
    await tester.pumpAndSettle();
    expect(find.text('Close 2 tabs?'), findsOneWidget);
    expect(find.textContaining('2 of them have unsaved text'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(ctl.tabs, hasLength(3));
    await tester.tap(find.text(b.title), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Close others'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Close'));
    await tester.pumpAndSettle();
    expect(ctl.tabs, <SqlStudioTab>[b]);
  });

  testWidgets('result tabs are switched with the arrow keys and say what happened', (WidgetTester tester) async {
    final semantics = tester.ensureSemantics();
    final scope = await pumpStudio(tester, FakeEngine());
    final tab = scope.sqlStudio.newTab(sql: 'SELECT 1; SELECT 2; SELECT boom; SELECT 4');
    await tab.run(RunScope.script);
    await tester.pumpAndSettle();
    expect(tab.activeRun, 2);
    expect(find.bySemanticsLabel(RegExp('^Result 1, succeeded')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^Result 3, failed')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^Result 4, not run')), findsOneWidget);

    await tester.tap(find.bySemanticsLabel(RegExp('^Result 2, succeeded')));
    await tester.pumpAndSettle();
    expect(tab.activeRun, 1);
    Focus.of(tester.element(find.text('SELECT 2').last)).requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(tab.activeRun, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(tab.activeRun, 0, reason: 'the first one: nowhere to go');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(tab.activeRun, 2);
    expect(find.textContaining('syntax error'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('in a long script the result shown has its tab in view', (WidgetTester tester) async {
    final scope = await pumpStudio(tester, FakeEngine());
    final sql = <String>[for (var i = 0; i < 120; i++) 'SELECT $i'].join('; ');
    final tab = scope.sqlStudio.newTab(sql: sql);
    await tab.run(RunScope.script);
    await tester.pumpAndSettle();
    expect(tab.activeRun, 119);
    expect(find.text('120'), findsOneWidget);
    tab.selectRun(0);
    await tester.pumpAndSettle();
    expect(find.text('120'), findsNothing);
    expect(find.text('SELECT 0').hitTestable(), findsOneWidget);

    // The focus follows to a tab that was not built yet.
    Focus.of(tester.element(find.text('SELECT 0'))).requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    await tester.pumpAndSettle();
    expect(tab.activeRun, 119);
    expect(Focus.of(tester.element(find.text('120'))).hasPrimaryFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(tab.activeRun, 118);
  });

  testWidgets('every command is reachable in the smallest window', (WidgetTester tester) async {
    final engine = FakeEngine();
    final (scope, tab) = await pumpConnected(tester, engine);
    tester.view.physicalSize = const Size(800, 560);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final more = find.byTooltip('More commands');
    await typeSql(tester, scope, 'select 1; select 2');
    await tester.tap(more);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Format'));
    await tester.pumpAndSettle();
    expect(tab.editor.text, 'SELECT 1;\n\nSELECT 2');

    await tester.tap(more);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Run all'));
    await tester.pumpAndSettle();
    expect(engine.executed.map(((String, String?, String) e) => e.$3), containsAllInOrder(<String>['SELECT 1', 'SELECT 2']));
    expect(tester.takeException(), isNull, reason: 'the results fit too');

    await tester.tap(more);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Row limit'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('100 rows'));
    await tester.pumpAndSettle();
    expect(tab.maxRows, 100);

    await typeSql(tester, scope, 'SELECT * FROM users');
    await tester.tap(more);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Explain'));
    await tester.pumpAndSettle();
    expect(engine.executed.last.$3, 'EXPLAIN SELECT * FROM users');
  });

  testWidgets('history lists runs, reopens them and clears after confirmation', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine);
    final tab = scope.sqlStudio.newTab(sql: 'SELECT 7; SELECT boom');
    await tab.run(RunScope.script);
    await tester.pumpAndSettle();
    await tester.tap(find.text('History'));
    await tester.pumpAndSettle();
    expect(find.text('SELECT boom'), findsWidgets);
    expect(find.text('SELECT 7'), findsWidgets);
    // In the computer's own time, as everywhere else.
    expect(find.text(describeTime(engine.history.first.startedAt)), findsWidgets);
    expect(find.textContaining('UTC'), findsNothing);

    await tester.tap(find.widgetWithText(HdsPressable, 'SELECT 7').first);
    await tester.pumpAndSettle();
    expect(scope.sqlStudio.tabs, hasLength(2));
    expect(scope.sqlStudio.active!.editor.text, 'SELECT 7');

    await tester.tap(find.byTooltip('Clear history…'));
    await tester.pumpAndSettle();
    expect(find.text('Clear query history?'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Clear history'));
    await tester.pumpAndSettle();
    expect(engine.calls, contains('clearQueryHistory'));
    expect(find.text('No history yet'), findsOneWidget);
  });

  testWidgets('without a project queries run but nothing is kept', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpStudio(tester, engine, project: false);
    scope.sqlStudio.newTab(sql: 'SELECT 1');
    await tester.pumpAndSettle();
    expect(find.text('No project open'), findsOneWidget);
    expect(find.byTooltip('Open or create a project to save queries'), findsOneWidget);
    await scope.sqlStudio.active!.run();
    await tester.pumpAndSettle();
    expect(find.text('answer'), findsOneWidget);
  });

  test('destructive statements are recognised past comments and WITH', () {
    expect(destructiveKeyword('DROP TABLE t'), 'DROP');
    expect(destructiveKeyword('  -- note\n/* c */ delete from t'), 'DELETE');
    expect(destructiveKeyword('WITH x AS (SELECT 1) UPDATE t SET a = 1'), 'UPDATE');
    expect(destructiveKeyword('truncate t'), 'TRUNCATE');
    expect(destructiveKeyword('SELECT * FROM deleted_rows'), isNull);
    expect(destructiveKeyword('INSERT INTO t VALUES (1)'), isNull);
    expect(destructiveKeyword('WITH x AS (SELECT 1) SELECT * FROM x'), isNull);
    expect(destructiveKeyword('-- note\rDROP TABLE t'), 'DROP', reason: 'DuckDB and PostgreSQL end the comment at CR');
  });
}
