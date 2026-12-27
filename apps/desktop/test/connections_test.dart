import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/app.dart';
import 'package:handu_forge/src/app/app_controller.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/connections/connection_dialogs.dart';
import 'package:handu_forge/src/connections/connections_controller.dart';
import 'package:handu_forge/src/connections/connections_page.dart' show columnValue, foreignKeyTarget;
import 'package:handu_forge/src/connections/database_location_dialog.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/platform/file_dialogs.dart';
import 'package:handu_forge/src/shell/shell.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';

/// Open dialog stand-in that always picks [path].
class PickDialogs extends FileDialogs {
  const PickDialogs(this.path);

  final String path;

  @override
  Future<String?> openLocation({required String label, List<String> extensions = const <String>[]}) async => path;
}

/// Answers connection tests when the test says so.
class SlowTestEngine extends FakeEngine {
  final List<Completer<TestResultDto>> answers = <Completer<TestResultDto>>[];

  TestResultDto ok(String version) => TestResultDto(ok: true, serverVersion: version, currentDatabase: 'app', elapsedMs: 1);

  @override
  Future<TestResultDto> testConnection(ConnectionSettingsDto settings, {String? password, String? profileId}) {
    answers.add(Completer<TestResultDto>());
    return answers.last.future;
  }
}

/// Holds the answer of a reconnect until the test lets it go.
class SlowReconnect extends FakeEngine {
  Completer<void>? gate;

  @override
  Future<SessionInfoDto> reconnect(String id) async {
    final s = await super.reconnect(id);
    await gate?.future;
    return s;
  }
}

/// Closes the session instead of reconnecting, as the engine does when the
/// saved settings are no longer those of the session.
class RefusedReconnect extends FakeEngine {
  @override
  Future<SessionInfoDto> reconnect(String id) async {
    open.remove(id);
    throw Exception('the settings changed: connect again to use them');
  }
}

/// Refuses to save, like the engine when the credential file is locked.
class RefusingEngine extends FakeEngine {
  String? refusal;

  @override
  Future<ConnectionProfileDto> saveConnection(SaveConnectionRequest r) async =>
      refusal == null ? await super.saveConnection(r) : throw Exception(refusal);
}

/// Answers what a server contains when the test says so.
class SlowListEngine extends FakeEngine {
  final Map<String, Completer<List<String>>> answers = <String, Completer<List<String>>>{};

  Future<List<String>> _ask(String what) => (answers[what] = Completer<List<String>>()).future;

  @override
  Future<List<String>> listDatabases(String id) => _ask(id);
  @override
  Future<List<String>> listSchemas(String id, String database) => _ask('$id/$database');
}

Future<AppScope> pumpConnections(WidgetTester tester, FakeEngine engine, {FileDialogs dialogs = const FileDialogs()}) async {
  tester.view.physicalSize = const Size(1600, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(HanduForgeApp(engine: engine, checkUpdatesOnLaunch: false, healthCheckInterval: null, dialogs: dialogs));
  await tester.pumpAndSettle();
  final scope = AppScope.of(tester.element(find.byType(Shell)));
  scope.app.setWorkspace(Workspace.connections);
  await tester.pumpAndSettle();
  return scope;
}

SaveConnectionRequest request(String name, {String? password, String? folderId}) => SaveConnectionRequest(
  name: name,
  folderId: folderId,
  settings: const ConnectionSettingsDto(
    driver: 'postgres',
    host: 'db.local',
    port: 5432,
    database: 'app',
    username: 'u',
    filePath: '',
    tlsMode: TlsModeDto.prefer,
    caCertPath: '',
    clientCertPath: '',
    clientKeyPath: '',
    readOnly: false,
    connectTimeoutSecs: 15,
    queryTimeoutSecs: 0,
    auth: '',
    options: <OptionDto>[],
  ),
  favorite: false,
  tags: const <String>['prod'],
  description: '',
  passwordAction: password == null ? PasswordAction.keep : PasswordAction.save,
  password: password,
  passwordStore: 'os',
);

/// [text] inside the connection tree (the overview pane lists names too).
Finder inTree(String text) => find.descendant(of: find.byKey(const Key('conn.tree')), matching: find.text(text));

/// Opens the editor for a new connection of the type [token], and fills in
/// the user, which every server needs.
Future<void> openNew(WidgetTester tester, {String token = 'postgres'}) async {
  await tester.tap(find.byTooltip('New connection'));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(ValueKey<String>('picker.$token')));
  await tester.pump();
  await tester.tap(find.byKey(const Key('editor.continue')));
  await tester.pumpAndSettle();
  final user = find.byKey(const Key('editor.user'));
  if (user.evaluate().isNotEmpty) {
    await tester.enterText(user, 'me');
    await tester.pumpAndSettle();
  }
}

/// Scrolls the editor to [f] and taps it.
Future<void> reach(WidgetTester tester, Finder f) async {
  // Typing scrolls its field into view for a moment; let that end first.
  await tester.pumpAndSettle();
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
  await tester.tap(f);
  await tester.pumpAndSettle();
}

String fieldText(WidgetTester tester, String key) => tester.widget<TextField>(find.byKey(Key(key))).controller!.text;

/// Tree rows also react to double taps, so a single tap is only decided
/// after the double-tap timeout.
Future<void> tapAndWait(WidgetTester tester, Finder f) async {
  await tester.tap(f);
  await tester.pump(const Duration(milliseconds: 500));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('empty workspace offers to create a connection', (WidgetTester tester) async {
    await pumpConnections(tester, FakeEngine());
    expect(find.text('No connections yet'), findsOneWidget);
    // In the empty tree and in the header of the overview.
    expect(find.text('New connection'), findsNWidgets(2));
  });

  testWidgets('editor tests and saves a connection with a vault password', (WidgetTester tester) async {
    final engine = FakeEngine();
    await pumpConnections(tester, engine);
    await openNew(tester);
    expect(tester.widget<Text>(find.byKey(const Key('editor.type'))).data, 'PostgreSQL');
    await tester.enterText(find.byKey(const Key('editor.name')), 'Orders DB');
    await tester.enterText(find.byKey(const Key('editor.host')), 'db.local');
    await tester.enterText(find.byKey(const Key('editor.password')), 'wrong');
    await tester.tap(find.byKey(const Key('editor.test')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Connection failed (auth)'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('editor.password')), 'secret');
    await tester.tap(find.byKey(const Key('editor.test')));
    await tester.pumpAndSettle();
    expect(find.textContaining('PostgreSQL 16 (fake)'), findsOneWidget);

    await reach(tester, find.text('Save password'));
    await tester.tap(find.byKey(const Key('editor.save')));
    await tester.pumpAndSettle();
    expect(engine.calls, contains('saveConnection:Orders DB:save'));
    expect(engine.savedPasswords.values.single, 'secret');
    expect(find.text('Orders DB'), findsWidgets);
  });

  testWidgets('servers are verified by default and a changed host needs the password typed', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpConnections(tester, engine);

    // New connections check the certificate; weaker modes are flagged.
    await openNew(tester);
    expect(find.text('Verify full (certificate and host name)'), findsOneWidget);
    expect(find.byKey(const Key('editor.tlsWarning')), findsNothing);
    await tester.enterText(find.byKey(const Key('editor.host')), 'db.example.com');
    await tester.ensureVisible(find.text('Verify full (certificate and host name)'));
    await tester.tap(find.text('Verify full (certificate and host name)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Require (encrypt, no verification)').last);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('editor.tlsWarning')), findsOneWidget);
    await tester.enterText(find.byKey(const Key('editor.host')), 'localhost');
    await tester.pump();
    expect(find.byKey(const Key('editor.tlsWarning')), findsNothing, reason: 'this computer');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // A saved password is tested only against the server it was saved for.
    await engine.saveConnection(request('Prod', password: 'secret'));
    await scope.connections.load();
    await tester.pumpAndSettle();
    await tapAndWait(tester, inTree('Prod'));
    await tester.tap(find.byTooltip('Edit'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('editor.test')));
    await tester.pumpAndSettle();
    expect(engine.calls, contains('testConnection:db.local:saved'));
    await tester.enterText(find.byKey(const Key('editor.host')), 'attacker.example');
    await tester.tap(find.byKey(const Key('editor.test')));
    await tester.pumpAndSettle();
    expect(engine.calls, contains('testConnection:attacker.example'));
    expect(engine.calls, isNot(contains('testConnection:attacker.example:saved')));
    expect(find.textContaining('Connection failed (auth)'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // Saving changed settings closes the open session.
    await tester.tap(find.byKey(const Key('conn.connect')));
    await tester.pumpAndSettle();
    expect(engine.open, contains('conn-0'));
    final p = scope.connections.profile('conn-0')!.settings!;
    final ro = ConnectionSettingsDto(
      driver: p.driver,
      host: p.host,
      port: p.port,
      database: p.database,
      username: p.username,
      filePath: p.filePath,
      tlsMode: p.tlsMode,
      caCertPath: p.caCertPath,
      clientCertPath: p.clientCertPath,
      clientKeyPath: p.clientKeyPath,
      readOnly: true,
      connectTimeoutSecs: p.connectTimeoutSecs,
      queryTimeoutSecs: p.queryTimeoutSecs,
      auth: p.auth,
      options: p.options,
    );
    await scope.connections.save(
      SaveConnectionRequest(
        id: 'conn-0',
        name: 'Prod',
        settings: ro,
        favorite: false,
        tags: const <String>[],
        description: '',
        passwordAction: PasswordAction.keep,
        passwordStore: 'os',
      ),
    );
    await tester.pumpAndSettle();
    expect(engine.open, isNot(contains('conn-0')));
    expect(scope.connections.isConnected('conn-0'), isFalse);
  });

  testWidgets('settings the form does not show survive an edit', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpConnections(tester, engine);
    final r = request('Prod', password: 'secret');
    final s = r.settings;
    const kept = <OptionDto>[OptionDto(key: 'role', value: 'reader')];
    await engine.saveConnection(
      SaveConnectionRequest(
        name: r.name,
        settings: ConnectionSettingsDto(
          driver: s.driver,
          host: s.host,
          port: s.port,
          database: s.database,
          username: s.username,
          filePath: s.filePath,
          tlsMode: s.tlsMode,
          caCertPath: s.caCertPath,
          clientCertPath: s.clientCertPath,
          clientKeyPath: s.clientKeyPath,
          readOnly: s.readOnly,
          connectTimeoutSecs: s.connectTimeoutSecs,
          queryTimeoutSecs: s.queryTimeoutSecs,
          auth: 'password',
          options: kept,
        ),
        favorite: false,
        tags: r.tags,
        description: '',
        passwordAction: r.passwordAction,
        password: r.password,
        passwordStore: r.passwordStore,
      ),
    );
    await scope.connections.load();
    await tester.pumpAndSettle();
    await tapAndWait(tester, inTree('Prod'));
    await tester.tap(find.byTooltip('Edit'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('editor.host')), 'db2.local');
    await tester.pump();
    await tester.enterText(find.byKey(const Key('editor.password')), 'secret2');
    await tester.tap(find.byKey(const Key('editor.save')));
    await tester.pumpAndSettle();
    final saved = engine.profiles.values.single.settings!;
    expect(saved.host, 'db2.local');
    expect(saved.auth, 'password');
    expect(saved.options, kept);
  });

  Future<AppScope> editSaved(WidgetTester tester, FakeEngine engine, {String? password = 'secret'}) async {
    final scope = await pumpConnections(tester, engine);
    await engine.saveConnection(request('Prod', password: password));
    engine.calls.clear();
    await scope.connections.load();
    await tester.pumpAndSettle();
    await tapAndWait(tester, inTree('Prod'));
    await tester.tap(find.byTooltip('Edit'));
    await tester.pumpAndSettle();
    return scope;
  }

  testWidgets('saving another server asks for the password again', (WidgetTester tester) async {
    final engine = FakeEngine();
    await editSaved(tester, engine);
    expect(find.byKey(const Key('editor.passwordSaved')), findsOneWidget);
    expect(find.byKey(const Key('editor.password')), findsNothing);
    expect(find.byKey(const Key('editor.changeType')), findsNothing, reason: 'the type of a saved connection stays');

    for (final (field, text, back) in const <(String, String, String)>[
      ('editor.host', 'attacker.example', 'db.local'),
      ('editor.port', '5433', '5432'),
    ]) {
      await tester.enterText(find.byKey(Key(field)), text);
      await tester.pump();
      expect(find.byKey(const Key('editor.passwordSaved')), findsNothing, reason: field);
      await tester.tap(find.byKey(const Key('editor.save')));
      await tester.pumpAndSettle();
      expect(find.text('Type the password again, or clear "Save password".'), findsOneWidget, reason: field);
      expect(engine.calls.where((String c) => c.startsWith('saveConnection')), isEmpty, reason: field);
      await tester.enterText(find.byKey(Key(field)), back);
      await tester.pump();
      expect(find.byKey(const Key('editor.passwordSaved')), findsOneWidget, reason: 'the same server again');
    }

    // A TLS change too.
    await reach(tester, find.byKey(const Key('editor.tls')));
    await tester.tap(find.text('Disable').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('editor.save')));
    await tester.pumpAndSettle();
    expect(engine.calls.where((String c) => c.startsWith('saveConnection')), isEmpty);

    // Typed again, it is saved for the new place.
    await tester.enterText(find.byKey(const Key('editor.password')), 'typed again');
    await tester.tap(find.byKey(const Key('editor.save')));
    await tester.pumpAndSettle();
    expect(engine.calls.last, 'saveConnection:Prod:save');
    expect(engine.savedPasswords.values.single, 'typed again');
  });

  testWidgets('another server without its password forgets the saved one', (WidgetTester tester) async {
    final engine = FakeEngine();
    await editSaved(tester, engine);
    await tester.enterText(find.byKey(const Key('editor.host')), 'db2.local');
    await reach(tester, find.text('Save password'));
    await tester.tap(find.byKey(const Key('editor.save')));
    await tester.pumpAndSettle();
    expect(engine.calls, contains('saveConnection:Prod:clear'));
    expect(engine.savedPasswords, isEmpty);
  });

  testWidgets('a new name keeps the password and an open session', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await editSaved(tester, engine);
    await scope.connections.connect('conn-0');
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('editor.name')), 'Production');
    await reach(tester, find.byKey(const ValueKey<String>('editor.color.#46A758')));
    await tester.tap(find.byKey(const Key('editor.save')));
    await tester.pumpAndSettle();
    expect(engine.calls, contains('saveConnection:Production:keep'));
    expect(engine.profiles.values.single.color, '#46A758');
    expect(scope.connections.isConnected('conn-0'), isTrue, reason: 'the settings are the same');
  });

  testWidgets('another vault needs the password typed, so none is lost', (WidgetTester tester) async {
    final engine = FakeEngine();
    await editSaved(tester, engine);
    await reach(tester, find.text('Encrypted file'));
    expect(find.byKey(const Key('editor.password')), findsOneWidget);
    await tester.tap(find.byKey(const Key('editor.save')));
    await tester.pumpAndSettle();
    expect(engine.calls.where((String c) => c.startsWith('saveConnection')), isEmpty);
    expect(engine.savedPasswords.values.single, 'secret');
  });

  testWidgets('what cannot be used is explained under its field and never sent', (WidgetTester tester) async {
    final engine = FakeEngine();
    await pumpConnections(tester, engine);
    await openNew(tester);
    expect(fieldText(tester, 'editor.port'), '5432');
    await tester.enterText(find.byKey(const Key('editor.host')), '');
    await tester.enterText(find.byKey(const Key('editor.port')), '54x2');
    for (final button in const <String>['editor.test', 'editor.save']) {
      await tester.tap(find.byKey(Key(button)));
      await tester.pumpAndSettle();
      expect(find.text('Host is required.'), findsOneWidget);
      expect(find.text('Enter a whole number from 1 to 65535.'), findsOneWidget);
    }
    expect(fieldText(tester, 'editor.port'), '54x2', reason: 'the text stays to be corrected');
    expect(engine.calls.where((String c) => c.startsWith('testConnection') || c.startsWith('saveConnection')), isEmpty);
    await tester.enterText(find.byKey(const Key('editor.host')), 'db.local');
    await tester.pump();
    expect(find.text('Host is required.'), findsNothing);
  });

  testWidgets('a test result goes when the settings change, also a late one', (WidgetTester tester) async {
    final engine = SlowTestEngine();
    await pumpConnections(tester, engine);
    await openNew(tester);
    await tester.tap(find.byKey(const Key('editor.test')));
    await tester.pump();
    expect(engine.answers, hasLength(1));
    await tester.enterText(find.byKey(const Key('editor.host')), 'other.local');
    await tester.pump();
    engine.answers.single.complete(engine.ok('Answer one'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Answer one'), findsNothing, reason: 'it was about another host');

    await tester.tap(find.byKey(const Key('editor.test')));
    await tester.pump();
    engine.answers.last.complete(engine.ok('Answer two'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Answer two'), findsOneWidget);
    // A click into a field is not a change.
    await tester.tap(find.byKey(const Key('editor.database')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Answer two'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('editor.password')), 'x');
    await tester.pump();
    expect(find.textContaining('Answer two'), findsNothing);
  });

  testWidgets('another type starts with its own settings; the rest stays', (WidgetTester tester) async {
    final engine = FakeEngine();
    await pumpConnections(tester, engine);
    await openNew(tester);
    await tester.enterText(find.byKey(const Key('editor.name')), 'Orders');
    await tester.enterText(find.byKey(const Key('editor.password')), 'typed');
    await reach(tester, find.byKey(const Key('editor.readOnly')));
    await reach(tester, find.byKey(const Key('editor.changeType')));
    await tester.tap(find.byKey(const ValueKey<String>('picker.mysql')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('editor.continue')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('editor.user')), 'me');
    expect(fieldText(tester, 'editor.name'), 'Orders');
    expect(fieldText(tester, 'editor.port'), '3306');
    expect(fieldText(tester, 'editor.password'), isEmpty);
    expect(find.text('Prefer (use when offered)'), findsNothing);
    await tester.tap(find.byKey(const Key('editor.save')));
    await tester.pumpAndSettle();
    final s = engine.profiles.values.single.settings!;
    expect((s.driver, s.port, s.readOnly, s.tlsMode), ('mysql', 3306, true, TlsModeDto.verifyFull));
  });

  testWidgets('a database file needs no server settings', (WidgetTester tester) async {
    final engine = FakeEngine();
    await pumpConnections(tester, engine, dialogs: const PickDialogs('/data/shop.sqlite'));
    await openNew(tester, token: 'sqlite');
    expect(find.byKey(const Key('editor.host')), findsNothing);
    expect(find.byKey(const Key('editor.password')), findsNothing);
    expect(find.byKey(const Key('editor.tls')), findsNothing);
    await tester.tap(find.byKey(const Key('editor.save')));
    await tester.pumpAndSettle();
    expect(find.text('Choose a file.'), findsOneWidget);
    await tester.tap(find.text('Browse'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('editor.save')));
    await tester.pumpAndSettle();
    final p = engine.profiles.values.single;
    expect((p.name, p.settings!.filePath, p.passwordStorage), ('shop.sqlite', '/data/shop.sqlite', 'none'));
    expect(find.text('File path'), findsOneWidget, reason: 'the properties show it');
  });

  testWidgets('the keyboard alone chooses a type and reaches the form', (WidgetTester tester) async {
    final engine = FakeEngine();
    await pumpConnections(tester, engine);
    await tester.tap(find.byTooltip('New connection'));
    await tester.pumpAndSettle();
    tester.testTextInput.enterText('maria');
    await tester.pumpAndSettle();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.byKey(const Key('editor.type'))).data, 'MariaDB');
    // The name has the focus, so typing goes there at once.
    tester.testTextInput.enterText('Shop');
    await tester.pumpAndSettle();
    expect(fieldText(tester, 'editor.name'), 'Shop');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('editor.name')), findsNothing);
    expect(engine.profiles, isEmpty);
  });

  testWidgets('both steps and every dialog fit the smallest window', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpConnections(tester, engine);
    tester.view.physicalSize = const Size(800, 560);
    await tester.pumpAndSettle();
    final context = tester.element(find.byType(Shell));
    unawaited(ConnectionEditorDialog.show(context, scope.connections));
    await tester.pumpAndSettle();
    const window = Rect.fromLTWH(0, 0, 800, 560);
    bool inside(Finder f) => window.contains(tester.getRect(f).topLeft) && window.contains(tester.getRect(f).bottomRight);
    expect(inside(find.byKey(const Key('editor.continue'))), isTrue);
    await tester.tap(find.byKey(const Key('editor.continue')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('editor.user')), 'me');
    // An error below the fold is brought into view.
    await reach(tester, find.byKey(const Key('editor.query_timeout')));
    await tester.enterText(find.byKey(const Key('editor.query_timeout')), 'soon');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('editor.name')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('editor.save')));
    await tester.pumpAndSettle();
    expect(inside(find.text('Enter seconds, or 0 for no limit.')), isTrue);
    expect(inside(find.byKey(const Key('editor.save'))) && inside(find.byKey(const Key('editor.test'))), isTrue);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    unawaited(confirmAction(context, title: 'Delete?', message: 'Gone for good.'));
    await tester.pumpAndSettle();
    expect(inside(find.widgetWithText(FilledButton, 'Delete')), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('connect prompts for a password and the navigator adapts to capabilities', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpConnections(tester, engine);
    await engine.saveConnection(request('Prod'));
    await scope.connections.load();
    await tester.pumpAndSettle();

    await tapAndWait(tester, inTree('Prod'));
    await tester.tap(find.byKey(const Key('conn.connect')));
    await tester.pumpAndSettle();
    expect(find.text('Password for Prod'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, 'secret');
    await tester.tap(find.text('Connect').last);
    await tester.pumpAndSettle();
    expect(engine.open, contains('conn-0'));
    expect(find.textContaining('Connected to PostgreSQL 16'), findsOneWidget);

    // Databases → schema → groups → objects.
    expect(find.text('postgres'), findsOneWidget);
    await tapAndWait(tester, find.byIcon(Icons.chevron_right).first);
    expect(find.text('public'), findsOneWidget);
    await tapAndWait(tester, find.byIcon(Icons.chevron_right).first);
    expect(find.text('Tables'), findsOneWidget);
    expect(find.text('Views'), findsOneWidget);
    expect(find.text('Functions'), findsOneWidget);
    await tapAndWait(tester, find.byIcon(Icons.chevron_right).first);

    await tapAndWait(tester, find.text('users'));
    expect(engine.calls, contains('describe:app.public.users'));
    expect(engine.calls, contains('preview:users:${ConnectionsController.previewLimit}'));
    expect(find.text('ada@example.com'), findsOneWidget);
    await tester.tap(find.text('Columns (2)'));
    await tester.pumpAndSettle();
    expect(find.text('email'), findsOneWidget);
    expect(find.text('PK'), findsOneWidget);
  });

  testWidgets('a refused save says why inside the dialog and keeps what was typed', (WidgetTester tester) async {
    final engine = RefusingEngine()..refusal = 'the credential file is locked';
    await pumpConnections(tester, engine);
    await openNew(tester);
    await tester.enterText(find.byKey(const Key('editor.host')), 'db.local');
    await tester.tap(find.byKey(const Key('editor.save')));
    await tester.pumpAndSettle();
    final reason = find.descendant(
      of: find.byKey(const Key('editor.saveError')),
      matching: find.textContaining('credential file is locked'),
    );
    expect(reason, findsOneWidget);
    expect(fieldText(tester, 'editor.host'), 'db.local');
    engine.refusal = null;
    await tester.tap(find.byKey(const Key('editor.save')));
    await tester.pumpAndSettle();
    expect(engine.profiles, hasLength(1));
  });

  testWidgets('a place in a database never mixes the answers of two choices', (WidgetTester tester) async {
    final engine = SlowListEngine();
    final scope = await pumpConnections(tester, engine);
    for (final name in const <String>['One', 'Two']) {
      await engine.saveConnection(request(name, password: 'secret'));
    }
    await scope.connections.load();
    await scope.connections.connect('conn-0');
    await scope.connections.connect('conn-1');
    await tester.pump();
    DatabaseLocation? chosen;
    unawaited(
      showDialog<DatabaseLocation>(
        context: tester.element(find.byType(Shell)),
        builder: (_) => DatabaseLocationDialog(
          connections: scope.connections,
          engine: engine,
          title: 'Where',
          confirm: 'Use',
          writable: true,
          askSchema: true,
        ),
      ).then((DatabaseLocation? v) => chosen = v),
    );
    // The bar of a running question never settles.
    Future<void> frames() async {
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    Future<void> choose(Finder field, String text) async {
      await tester.tap(field);
      await frames();
      await tester.tap(find.text(text).last);
      await frames();
    }

    final use = find.widgetWithText(FilledButton, 'Use');
    bool ready() => tester.widget<FilledButton>(use).onPressed != null;
    await frames();
    engine.answers.clear();
    await choose(find.byKey(const ValueKey<String>('target-connection')), 'One');
    final one = engine.answers['conn-0']!;
    await choose(find.byKey(const ValueKey<String>('target-connection')), 'Two');
    engine.answers['conn-1']!.complete(<String>['two_a', 'two_b']);
    await frames();
    engine.answers['conn-1/two_a']!.complete(<String>['only_in_a']);
    await frames();
    one.complete(<String>['one_a']);
    await frames();
    expect(find.text('one_a'), findsNothing, reason: 'a database of the other connection');
    expect(ready(), isTrue);

    // Another database: its schemas are not known yet.
    await choose(find.text('two_a'), 'two_b');
    expect(ready(), isFalse, reason: 'the schema shown would be of the other database');
    expect(find.text('only_in_a'), findsNothing);
    engine.answers['conn-1/two_b']!.completeError(Exception('no permission'));
    await frames();
    expect(find.textContaining('no permission'), findsOneWidget);
    expect(ready(), isFalse, reason: 'the schema is not known');
    await choose(find.text('two_b'), 'two_a');
    engine.answers['conn-1/two_a']!.complete(<String>['only_in_a']);
    await frames();
    await tester.tap(use);
    await frames();
    expect((chosen!.connectionId, chosen!.database, chosen!.schema), ('conn-1', 'two_a', 'only_in_a'));
  });

  testWidgets('deleting a connection asks for confirmation', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpConnections(tester, engine);
    await engine.saveConnection(request('Keep me', password: 'secret'));
    await scope.connections.load();
    await tester.pumpAndSettle();
    await tapAndWait(tester, inTree('Keep me'));

    await tester.tap(find.byTooltip('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete connection?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(engine.profiles, hasLength(1));

    await tester.tap(find.byTooltip('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(engine.profiles, isEmpty);
    expect(engine.savedPasswords, isEmpty);
  });

  testWidgets('folders nest, filter by tag and favorites', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpConnections(tester, engine);
    final ctl = scope.connections;
    await ctl.createFolder('Production', null);
    final folderId = engine.connFolders.single.id;
    await engine.saveConnection(request('In folder', folderId: folderId));
    await engine.saveConnection(request('Loose'));
    await ctl.load();
    await tester.pumpAndSettle();
    expect(find.text('Production'), findsWidgets);
    expect(inTree('In folder'), findsOneWidget, reason: 'folders start expanded');
    await tapAndWait(tester, find.descendant(of: find.byKey(const Key('conn.tree')), matching: find.byIcon(Icons.expand_more)));
    expect(inTree('In folder'), findsNothing, reason: 'folder collapsed');
    await ctl.load();
    await tester.pumpAndSettle();
    expect(inTree('In folder'), findsNothing, reason: 'a collapsed folder stays collapsed on reload');
    await tapAndWait(tester, find.byIcon(Icons.chevron_right).first);
    expect(inTree('In folder'), findsOneWidget);

    ctl.setFilter('loose');
    await tester.pumpAndSettle();
    expect(inTree('Loose'), findsOneWidget);
    expect(ctl.rows().map((TreeRow r) => r.label), <String>['Loose']);

    ctl.setFilter('');
    final inFolder = ctl.connections.firstWhere((ConnectionProfileDto c) => c.name == 'In folder');
    await ctl.toggleFavorite(inFolder);
    ctl.setFavoritesOnly(true);
    await tester.pumpAndSettle();
    expect(inTree('In folder'), findsOneWidget);
    expect(inTree('Loose'), findsNothing);

    // Deleting the folder keeps its connection.
    await ctl.deleteFolder(folderId);
    expect(engine.profiles[inFolder.id]!.folderId, isNull);
  });

  testWidgets('the overview lists every connection and a row opens it', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpConnections(tester, engine);
    await engine.saveConnection(request('Warehouse', password: 'secret'));
    await engine.saveConnection(request('Staging'));
    await scope.connections.load();
    await tester.pumpAndSettle();
    expect(find.text('All connections'), findsOneWidget);
    expect(find.text('Saved'), findsOneWidget);
    expect(find.text('db.local:5432/app'), findsNWidgets(2));
    expect(find.text('Not connected'), findsNWidgets(2));
    await scope.connections.connect('conn-0');
    await tester.pumpAndSettle();
    expect(find.text('Connected'), findsOneWidget);
    // Clicking a row in the overview selects that connection.
    await tester.tap(find.descendant(of: find.byType(InkWell), matching: find.text('Staging')).last);
    await tester.pumpAndSettle();
    expect(scope.connections.selectedKey, 'c:conn-1');
    expect(find.text('Properties'), findsOneWidget);
    expect(find.text('All connections'), findsNothing);
  });

  testWidgets('duplicate and disconnect go through the engine', (WidgetTester tester) async {
    final engine = FakeEngine();
    final scope = await pumpConnections(tester, engine);
    final ctl = scope.connections;
    await engine.saveConnection(request('Main', password: 'secret'));
    await ctl.load();
    final r = await ctl.connect('conn-0');
    expect(r.status, ConnectStatus.connected);
    await tester.pumpAndSettle();
    expect(find.text('1 connection open'), findsOneWidget);
    await ctl.duplicate('conn-0');
    expect(engine.profiles.values.map((ConnectionProfileDto p) => p.name), contains('Main (copy)'));
    await ctl.disconnect('conn-0');
    await tester.pumpAndSettle();
    expect(engine.calls, contains('disconnect:conn-0'));
    expect(find.text('1 connection open'), findsNothing);
  });

  ConnectionsFileEntryDto entry(String name, String host, TlsModeDto tls) =>
      ConnectionsFileEntryDto(name: name, driver: 'postgres', host: host, port: 5432, filePath: '', tlsMode: tls, readOnly: false);

  Future<void> enterPassphrase(WidgetTester tester) async {
    expect(find.text('Encrypted passwords'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, 'export-pass');
    await tester.tap(find.widgetWithText(FilledButton, 'Import'));
    await tester.pumpAndSettle();
  }

  testWidgets('an import shows where each connection goes before asking for the passphrase', (WidgetTester tester) async {
    final engine = FakeEngine()
      ..connectionsFileSummary = ConnectionsFileSummaryDto(
        connections: 2,
        folders: 0,
        hasPasswords: true,
        passwordsBound: true,
        entries: <ConnectionsFileEntryDto>[entry('Prod', 'db.prod', TlsModeDto.verifyFull), entry('Old', 'db.old', TlsModeDto.disable)],
        skipped: const <SkippedConnectionDto>[SkippedConnectionDto(name: 'Lake', reason: 'this version does not know "lake"')],
      );
    final scope = await pumpConnections(tester, engine, dialogs: const PickDialogs('/in/connections.json'));
    await tester.tap(find.byTooltip('Import connections'));
    await tester.pumpAndSettle();

    expect(find.text('Import connections?'), findsOneWidget);
    final prod = tester.widget<Text>(find.byKey(const ValueKey<String>('import.entry.Prod')));
    expect(prod.textSpan!.toPlainText(), contains('db.prod:5432'));
    expect(prod.textSpan!.toPlainText(), isNot(contains('TLS')));
    final old = tester.widget<Text>(find.byKey(const ValueKey<String>('import.entry.Old')));
    expect(old.textSpan!.toPlainText(), contains('db.old:5432'));
    expect(old.textSpan!.toPlainText(), contains('not encrypted'));
    expect(find.byKey(const Key('import.unboundWarning')), findsNothing, reason: 'the passwords are bound');
    expect(tester.widget<Text>(find.byKey(const Key('import.skipped'))).data, contains('Lake: this version does not know "lake"'));

    await tester.tap(find.byKey(const Key('import.confirm')));
    await tester.pumpAndSettle();
    await enterPassphrase(tester);
    expect(engine.connectionImports, <(String?, bool)>[('export-pass', false)]);
    expect(scope.app.notifications.records.first.notice.message, endsWith('Left out: Lake.'));
  });

  testWidgets('passwords of an older export are imported only when the user confirms them', (WidgetTester tester) async {
    final engine = FakeEngine()
      ..connectionsFileSummary = ConnectionsFileSummaryDto(
        connections: 1,
        folders: 0,
        hasPasswords: true,
        passwordsBound: false,
        entries: <ConnectionsFileEntryDto>[entry('Prod', 'db.prod', TlsModeDto.verifyFull)],
        skipped: const <SkippedConnectionDto>[],
      );
    final scope = await pumpConnections(tester, engine, dialogs: const PickDialogs('/in/old.json'));

    // By default the connections import without their passwords, and no
    // passphrase is asked for.
    await tester.tap(find.byTooltip('Import connections'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('import.unboundWarning')), findsOneWidget);
    expect(find.text('Import without passwords'), findsOneWidget);
    await tester.tap(find.byKey(const Key('import.confirm')));
    await tester.pumpAndSettle();
    expect(find.text('Encrypted passwords'), findsNothing);
    expect(engine.connectionImports, <(String?, bool)>[(null, false)]);
    expect(scope.app.notifications.records.first.notice.message, contains('0 passwords'));

    // Confirmed: the passphrase is asked for and the engine told.
    await tester.tap(find.byTooltip('Import connections'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('import.acceptUnbound')));
    await tester.pumpAndSettle();
    expect(find.text('Continue'), findsOneWidget);
    await tester.tap(find.byKey(const Key('import.confirm')));
    await tester.pumpAndSettle();
    await enterPassphrase(tester);
    expect(engine.connectionImports.last, ('export-pass', true));
    expect(scope.app.notifications.records.first.notice.message, contains('1 password.'));

    // Cancelling the review imports nothing.
    await tester.tap(find.byTooltip('Import connections'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(engine.connectionImports, hasLength(2));
  });

  test('the fake engine refuses to keep a password for another server, as the engine does', () async {
    final engine = FakeEngine();
    final saved = await engine.saveConnection(request('Prod', password: 'secret'));
    final s = saved.settings!;
    SaveConnectionRequest keep(String host, {String? schema}) => SaveConnectionRequest(
      id: saved.id,
      name: 'Prod',
      settings: ConnectionSettingsDto(
        driver: s.driver,
        auth: s.auth,
        options: s.options,
        host: host,
        port: s.port,
        database: schema ?? s.database,
        username: s.username,
        filePath: s.filePath,
        tlsMode: s.tlsMode,
        caCertPath: s.caCertPath,
        clientCertPath: s.clientCertPath,
        clientKeyPath: s.clientKeyPath,
        readOnly: s.readOnly,
        connectTimeoutSecs: s.connectTimeoutSecs,
        queryTimeoutSecs: s.queryTimeoutSecs,
      ),
      favorite: false,
      tags: const <String>[],
      description: '',
      passwordAction: PasswordAction.keep,
      passwordStore: 'os',
    );
    await expectLater(engine.saveConnection(keep('elsewhere.example')), throwsA(isA<Exception>()));
    expect(engine.profiles[saved.id]!.settings!.host, s.host);
    await engine.saveConnection(keep(s.host, schema: 'other'));
    expect(engine.savedPasswords[saved.id], 'secret');
  });

  testWidgets('settings saved while Reconnect runs do not leave a closed session shown as open', (WidgetTester tester) async {
    final engine = SlowReconnect();
    final scope = await pumpConnections(tester, engine);
    final ctl = scope.connections;
    final r = request('Main', password: 'secret');
    await engine.saveConnection(r);
    await ctl.load();
    await ctl.connect('conn-0');
    final gate = engine.gate = Completer<void>();
    final done = ctl.reconnect('conn-0');
    await tester.pump();
    // The engine closes the session when the changed settings are saved.
    engine.open.remove('conn-0');
    gate.complete();
    await done;
    await tester.pumpAndSettle();
    expect(ctl.isConnected('conn-0'), isFalse);
    expect(scope.app.notifications.records.where((r) => r.notice.message.startsWith('Reconnected')), isEmpty);
    // Without that it stays open and says so.
    engine.gate = null;
    await ctl.connect('conn-0');
    await ctl.reconnect('conn-0');
    await tester.pumpAndSettle();
    expect(ctl.isConnected('conn-0'), isTrue);
    expect(scope.app.notifications.records.first.notice.message, 'Reconnected to Main.');
  });

  test('a Reconnect the engine refuses does not leave the closed session shown as open', () async {
    final engine = RefusedReconnect();
    final app = AppController(engine);
    final ctl = ConnectionsController(engine, app, healthInterval: null);
    addTearDown(app.dispose);
    addTearDown(ctl.dispose);
    await engine.saveConnection(request('Main', password: 'secret'));
    await ctl.load();
    await ctl.connect('conn-0');
    expect(ctl.isConnected('conn-0'), isTrue);
    expect(await ctl.reconnect('conn-0'), isFalse);
    expect(ctl.isConnected('conn-0'), isFalse);
    expect(app.notifications.records.first.notice.message, contains('connect again'));
  });

  test('what the engine reads of columns and foreign keys is written out', () {
    ColumnInfoDto column({String? value, bool identity = false, String? generated, String? onUpdate}) => ColumnInfoDto(
      name: 'c',
      dataType: 'integer',
      nullable: true,
      defaultValue: value,
      primaryKey: false,
      comment: '',
      identity: identity,
      generated: generated,
      onUpdate: onUpdate,
    );
    expect(columnValue(column()), '');
    expect(columnValue(column(value: '0')), '0');
    expect(columnValue(column(value: "nextval('s')", identity: true)), 'numbered by the database');
    expect(columnValue(column(generated: 'a + 1')), 'calculated: a + 1');
    expect(columnValue(column(generated: '')), 'calculated', reason: 'SQLite does not say from what');
    expect(columnValue(column(value: 'now()', onUpdate: 'now()')), 'now(), on update now()');

    ConstraintInfoDto key({String? schema, String? onDelete, bool enforced = true}) => ConstraintInfoDto(
      name: 'fk',
      kind: 'foreign_key',
      columns: const <String>['a'],
      referencedTable: 'users',
      referencedSchema: schema,
      referencedColumns: const <String>['id', 'part'],
      onDelete: onDelete,
      enforced: enforced,
      definition: '',
    );
    expect(foreignKeyTarget(key()), 'users(id, part)');
    expect(
      foreignKeyTarget(key(schema: 'auth', onDelete: 'set_null', enforced: false)),
      'auth.users(id, part), on delete set null, not enforced',
    );
  });
}
