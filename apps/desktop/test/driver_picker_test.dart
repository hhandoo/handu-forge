import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/connections/driver_catalog.dart';
import 'package:handu_forge/src/connections/driver_picker.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';

/// A database type made up for these tests, so that they cover categories
/// and support levels no present engine has.
DriverInfoDto madeUp(
  String token,
  String label, {
  DriverCategoryDto category = DriverCategoryDto.cloudWarehouse,
  SupportLevelDto level = SupportLevelDto.untested,
  List<String> versions = const <String>[],
  List<String> aliases = const <String>[],
}) {
  final d = FakeEngine.drivers.first;
  return DriverInfoDto(
    token: token,
    label: label,
    fileBased: false,
    defaultPort: 443,
    capabilities: d.capabilities,
    category: category,
    aliases: aliases,
    summary: 'Made up for a test',
    fields: d.fields,
    authMethods: d.authMethods,
    tlsModes: d.tlsModes,
    caHint: '',
    sql: d.sql,
    modeling: d.modeling,
    readOnly: ReadOnlyLevelDto.clientOnly,
    support: DriverSupportDto(level: level, versions: versions, limits: const <String>['Known gap.']),
    notes: const <String>[],
  );
}

class _Host extends StatefulWidget {
  const _Host(this.drivers, this.confirmed);

  final List<DriverInfoDto> drivers;
  final List<String?> confirmed;

  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  late String? selected = widget.drivers.first.token;

  @override
  Widget build(BuildContext context) => DriverPicker(
    drivers: widget.drivers,
    selected: selected,
    onSelected: (String? t) => setState(() => selected = t),
    onConfirm: () => widget.confirmed.add(selected),
  );
}

void main() {
  final all = <DriverInfoDto>[
    ...FakeEngine.drivers,
    madeUp('frost', 'Frostlake', aliases: const <String>['café']),
  ];
  List<String> tokens(Iterable<DriverInfoDto> d) => <String>[for (final x in d) x.token];

  test('search ranks names that begin with it, then names, aliases and categories', () {
    expect(tokens(searchDrivers(all, '')), tokens(all));
    expect(tokens(searchDrivers(all, 'SQL')), <String>['sqlite', 'postgres', 'mysql']);
    expect(tokens(searchDrivers(all, 'pg')), <String>['postgres']);
    expect(tokens(searchDrivers(all, 'CAFE')), <String>['frost'], reason: 'accents and case do not matter');
    expect(tokens(searchDrivers(all, 'cloud lake')), <String>['frost'], reason: 'all words must match');
    expect(tokens(searchDrivers(all, 'files')), <String>['sqlite', 'duckdb']);
    expect(searchDrivers(all, 'oracle'), isEmpty);
  });

  test('categories without a type are left out', () {
    expect(
      <DriverCategoryDto>[for (final g in groupDrivers(all)) g.$1],
      <DriverCategoryDto>[DriverCategoryDto.localFile, DriverCategoryDto.relational, DriverCategoryDto.cloudWarehouse],
    );
  });

  test('the support level is said in words and never claims more than was tested', () {
    expect(supportDetails(FakeEngine.drivers.first), startsWith('Tested with PostgreSQL 16.'));
    final untested = supportDetails(all.last);
    expect(untested, startsWith('Untested.'));
    expect(untested, endsWith('Known gap.'));
    expect(untested.toLowerCase(), isNot(contains('supported')));
    expect(
      supportDetails(madeUp('x', 'X', level: SupportLevelDto.partlyTested, versions: const <String>['1'])),
      startsWith('Partly tested with X 1.'),
    );
    expect(driverSemantics(FakeEngine.drivers.first), 'PostgreSQL, relational server, tested');
  });

  test('a list shows where a connection points, also without a host', () {
    ConnectionSettingsDto s({String host = '', int port = 0, String file = '', List<OptionDto> options = const <OptionDto>[]}) =>
        ConnectionSettingsDto(
          driver: 'x',
          host: host,
          port: port,
          database: file.isEmpty ? 'app' : '',
          username: '',
          filePath: file,
          tlsMode: TlsModeDto.disable,
          caCertPath: '',
          clientCertPath: '',
          clientKeyPath: '',
          readOnly: false,
          connectTimeoutSecs: 15,
          queryTimeoutSecs: 0,
          auth: '',
          options: options,
        );
    expect(settingsTarget(s(host: 'db', port: 1), FakeEngine.drivers.first), 'db:1/app');
    expect(settingsTarget(s(file: '/a.db'), FakeEngine.drivers[3]), '/a.db');
    expect(settingsTarget(s(host: 'db', port: 1), null), 'db:1/app', reason: 'a type this version does not know');
    const account = DriverFieldDto(
      key: 'account',
      label: 'Account',
      hint: '',
      help: '',
      kind: FieldKindDto.text,
      group: FieldGroupDto.server,
      required_: true,
      defaultValue: '',
      choices: <ChoiceDto>[],
      fileExtensions: <String>[],
      onlyAuth: <String>[],
      endpoint: true,
    );
    final d = all.last;
    final cloud = DriverInfoDto(
      token: d.token,
      label: d.label,
      fileBased: false,
      defaultPort: 0,
      capabilities: d.capabilities,
      category: d.category,
      aliases: d.aliases,
      summary: d.summary,
      fields: const <DriverFieldDto>[account],
      authMethods: d.authMethods,
      tlsModes: d.tlsModes,
      caHint: '',
      sql: d.sql,
      modeling: d.modeling,
      readOnly: d.readOnly,
      support: d.support,
      notes: d.notes,
    );
    expect(
      settingsTarget(
        s(
          options: const <OptionDto>[OptionDto(key: 'account', value: 'acme')],
        ),
        cloud,
      ),
      'acme/app',
    );
  });

  Future<List<String?>> pump(WidgetTester tester, {double width = 720, List<DriverInfoDto>? drivers}) async {
    tester.view.physicalSize = const Size(800, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final confirmed = <String?>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: buildHdsTheme(Brightness.dark),
        home: Scaffold(
          body: Center(
            child: SizedBox(width: width, height: 420, child: _Host(drivers ?? all, confirmed)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return confirmed;
  }

  String? selected(WidgetTester tester) => tester.widget<DriverPicker>(find.byType(DriverPicker)).selected;

  testWidgets('the keyboard alone searches, moves and confirms', (WidgetTester tester) async {
    final confirmed = await pump(tester);
    // The list starts with the files on this computer.
    Future<void> press(LogicalKeyboardKey k) async {
      await tester.sendKeyEvent(k);
      await tester.pumpAndSettle();
    }

    await press(LogicalKeyboardKey.arrowDown);
    expect(selected(tester), 'postgres', reason: 'the first Down only goes to the list');
    await press(LogicalKeyboardKey.arrowDown);
    expect(selected(tester), 'mysql');
    await press(LogicalKeyboardKey.end);
    expect(selected(tester), 'frost');
    await press(LogicalKeyboardKey.home);
    expect(selected(tester), 'sqlite');
    await press(LogicalKeyboardKey.enter);
    expect(confirmed, <String>['sqlite']);

    // Up from the first row goes back to the search field.
    await press(LogicalKeyboardKey.arrowUp);
    tester.testTextInput.enterText('maria');
    await tester.pumpAndSettle();
    expect(selected(tester), 'mariadb');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    expect(confirmed, <String>['sqlite', 'mariadb']);
  });

  testWidgets('nothing found says so and can be cleared; nothing can be confirmed then', (WidgetTester tester) async {
    final confirmed = await pump(tester);
    await tester.enterText(find.byKey(const Key('picker.search')), 'oracle');
    await tester.pumpAndSettle();
    expect(find.text('No database type matches'), findsOneWidget);
    expect(selected(tester), isNull);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    expect(confirmed, isEmpty);
    await tester.tap(find.byKey(const Key('picker.clear')));
    await tester.pumpAndSettle();
    expect(selected(tester), 'sqlite');
    expect(find.text('PostgreSQL'), findsOneWidget);
  });

  testWidgets('a category narrows the list, as a rail or as a menu', (WidgetTester tester) async {
    await pump(tester);
    expect(find.byKey(const ValueKey<String>('picker.category.analytical')), findsNothing, reason: 'it has no type');
    await tester.tap(find.byKey(const ValueKey<String>('picker.category.cloudWarehouse')));
    await tester.pumpAndSettle();
    expect(selected(tester), 'frost');
    expect(find.byKey(const ValueKey<String>('picker.postgres')), findsNothing);
    expect(find.text('Untested'), findsOneWidget);

    await pump(tester, width: 480);
    expect(find.byKey(const ValueKey<String>('picker.category.all')), findsNothing);
    await tester.tap(find.byKey(const Key('picker.categoryMenu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Files (2)').last);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('picker.duckdb')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('picker.postgres')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a long list keeps the chosen row in view, and rows are named for a screen reader', (WidgetTester tester) async {
    final semantics = tester.ensureSemantics();
    await pump(
      tester,
      drivers: <DriverInfoDto>[
        ...all,
        for (var i = 0; i < 30; i++) madeUp('t$i', 'Type $i', category: DriverCategoryDto.other),
      ],
    );
    expect(find.bySemanticsLabel('PostgreSQL, relational server, tested'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    await tester.pumpAndSettle();
    expect(selected(tester), 't29');
    final row = tester.getRect(find.byKey(const ValueKey<String>('picker.t29')));
    final list = tester.getRect(find.byKey(const Key('picker.list')));
    expect(row.bottom, lessThanOrEqualTo(list.bottom + 0.1));
    semantics.dispose();
  });
}
