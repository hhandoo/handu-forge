import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/connections/driver_form.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/platform/file_dialogs.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';

DriverFieldDto field(
  String key,
  String label, {
  FieldKindDto kind = FieldKindDto.text,
  FieldGroupDto group = FieldGroupDto.server,
  bool required = false,
  String defaultValue = '',
  List<ChoiceDto> choices = const <ChoiceDto>[],
  List<String> onlyAuth = const <String>[],
  FieldConditionDto? visibleWhen,
  int? min,
  int? max,
}) => DriverFieldDto(
  key: key,
  label: label,
  hint: '',
  help: '',
  kind: kind,
  group: group,
  required_: required,
  defaultValue: defaultValue,
  choices: choices,
  min: min,
  max: max,
  fileExtensions: const <String>[],
  onlyAuth: onlyAuth,
  visibleWhen: visibleWhen,
  endpoint: false,
);

AuthMethodDto method(String token, {String? user, String? secret}) => AuthMethodDto(
  token: token,
  label: token,
  help: '',
  usernameLabel: user,
  secretLabel: secret,
  secretRequired: false,
  support: SupportLevelDto.tested,
);

/// A type with every kind of field, which none of the present engines has.
final DriverInfoDto cloud = () {
  final d = FakeEngine.drivers.first;
  return DriverInfoDto(
    token: 'cloud',
    label: 'Cloud',
    fileBased: false,
    defaultPort: 443,
    capabilities: d.capabilities,
    category: DriverCategoryDto.cloudWarehouse,
    aliases: const <String>[],
    summary: 'Made up for a test',
    fields: <DriverFieldDto>[
      field('account', 'Account', required: true),
      field('username', 'User', group: FieldGroupDto.signIn, required: true),
      field('key_file', 'Key file', kind: FieldKindDto.file, group: FieldGroupDto.signIn, onlyAuth: const <String>['key'], required: true),
      field('session', 'Session', kind: FieldKindDto.bool, group: FieldGroupDto.advanced, defaultValue: 'false'),
      field(
        'session_minutes',
        'Minutes',
        kind: FieldKindDto.number,
        group: FieldGroupDto.advanced,
        required: true,
        defaultValue: '10',
        min: 1,
        visibleWhen: const FieldConditionDto(key: 'session', values: <String>['true']),
      ),
      field(
        'region',
        'Region',
        kind: FieldKindDto.choice,
        defaultValue: 'eu',
        choices: const <ChoiceDto>[
          ChoiceDto(value: 'eu', label: 'Europe'),
          ChoiceDto(value: 'us', label: 'America'),
        ],
      ),
    ],
    authMethods: <AuthMethodDto>[
      method('password', user: 'User', secret: 'Password'),
      method('key', user: 'Service name', secret: 'Passphrase'),
      method('browser'),
    ],
    tlsModes: const <TlsModeDto>[],
    caHint: '',
    sql: d.sql,
    modeling: d.modeling,
    readOnly: ReadOnlyLevelDto.clientOnly,
    support: d.support,
    notes: const <String>[],
  );
}();

Map<String, String> options(ConnectionSettingsDto s) => <String, String>{for (final o in s.options) o.key: o.value};

void main() {
  DriverFormModel model(DriverInfoDto d, {ConnectionSettingsDto? existing}) {
    final m = DriverFormModel(d, existing: existing);
    addTearDown(m.dispose);
    return m;
  }

  test('the way to sign in decides which fields show, what they are called and what is sent', () {
    final m = model(cloud);
    List<String> signIn() => <String>[for (final f in m.visible(FieldGroupDto.signIn)) m.labelOf(f)];
    expect(m.auth, 'password');
    expect(signIn(), <String>['User']);
    m.controller('username').text = 'me';
    m.auth = 'key';
    expect(signIn(), <String>['Service name', 'Key file']);
    m.controller('key_file').text = '/k.pem';
    expect(options(m.settings()), containsPair('key_file', '/k.pem'));

    m.auth = 'browser';
    expect(signIn(), isEmpty);
    final hidden = m.settings();
    expect((hidden.auth, hidden.username), ('browser', ''));
    expect(options(hidden), isNot(contains('key_file')), reason: 'a hidden field is not sent');
    m.auth = 'key';
    expect(m.settings().username, 'me', reason: 'and its text is still there');
    expect(m.value('key_file'), '/k.pem');
  });

  test('a field that depends on another is only checked while it shows', () {
    final m = model(cloud);
    m.controller('account').text = 'acme';
    m.controller('username').text = 'me';
    m.controller('session_minutes').text = 'many';
    expect(m.errors, isEmpty);
    m.controller('session').text = 'true';
    expect(m.errors, <String, String>{'session_minutes': 'Enter a whole number, 1 or more.'});
    expect(m.errorFor('session_minutes'), isNull, reason: 'not before the user tried');
    expect(m.check(), isFalse);
    expect(m.errorFor('session_minutes'), isNotNull);
    m.controller('session_minutes').text = '30';
    expect(m.check(), isTrue);
    expect(options(m.settings()), <String, String>{'account': 'acme', 'session': 'true', 'session_minutes': '30'});
  });

  test('opening and saving a connection changes nothing', () {
    const s = ConnectionSettingsDto(
      driver: 'cloud',
      host: '',
      port: 443,
      database: '',
      username: ' me ',
      filePath: '',
      tlsMode: TlsModeDto.disable,
      caCertPath: '',
      clientCertPath: '',
      clientKeyPath: '',
      readOnly: true,
      connectTimeoutSecs: 7,
      queryTimeoutSecs: 9,
      auth: 'key',
      options: <OptionDto>[
        OptionDto(key: 'account', value: 'acme'),
        OptionDto(key: 'from_a_newer_version', value: 'x'),
        OptionDto(key: 'key_file', value: '/k.pem'),
        OptionDto(key: 'region', value: 'eu'),
      ],
    );
    final out = model(cloud, existing: s).settings();
    expect((out.port, out.username, out.auth, out.readOnly), (443, ' me ', 'key', true));
    expect((out.connectTimeoutSecs, out.queryTimeoutSecs), (7, 9));
    expect(out.options, s.options);
  });

  test('a number is a number: no hexadecimal, no typo turned into 0', () {
    final m = model(FakeEngine.drivers.first);
    for (final bad in const <String>['0x50', '0', '65536', '54 32', '-1', '99999999999999999999']) {
      m.controller('port').text = bad;
      expect(m.errors.keys, contains('port'), reason: bad);
    }
    m.controller('port').text = ' 5432 ';
    m.controller('username').text = 'me';
    expect(m.errors, isEmpty);
    expect(m.settings().port, 5432);
    m.connectTimeout.text = '0';
    expect(m.errors.keys, <String>[DriverFormModel.connectTimeoutKey]);
  });

  test('a client certificate and its key belong together', () {
    final m = model(FakeEngine.drivers.first);
    m.controller('username').text = 'me';
    m.certPath.text = '/c.pem';
    expect(m.errors.keys, <String>[DriverFormModel.keyKey]);
    m.tlsMode = TlsModeDto.disable;
    expect(m.errors, isEmpty);
    // The engine would refuse the certificate without its key, and the form
    // shows neither now.
    expect(m.settings().clientCertPath, isEmpty);
    m.tlsMode = TlsModeDto.require;
    expect(m.settings().clientCertPath, '/c.pem', reason: 'the text was kept');
  });

  test('TLS files saved for a connection without TLS stay with it', () {
    final server = FakeEngine.drivers.first;
    final typed = model(server)
      ..caPath.text = '/ca.pem'
      ..tlsMode = TlsModeDto.require;
    final saved = typed.settings();
    final m = model(server, existing: saved)..tlsMode = TlsModeDto.disable;
    expect(m.settings().caCertPath, '/ca.pem');
    m.caPath.text = '/typed.pem';
    expect(m.settings().caCertPath, '/ca.pem', reason: 'what is hidden is not sent');
  });

  testWidgets('the fields are drawn by kind and used with the keyboard', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final m = model(cloud)..auth = 'key';
    await tester.pumpWidget(
      MaterialApp(
        theme: buildHdsTheme(Brightness.light),
        home: Scaffold(
          body: SingleChildScrollView(
            child: ListenableBuilder(
              listenable: m,
              builder: (BuildContext context, _) => Column(
                children: <Widget>[for (final g in FieldGroupDto.values) DriverFieldsView(model: m, group: g, dialogs: const _Dialogs())],
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.byKey(const Key('editor.session_minutes')), findsNothing);
    await tester.tap(find.byKey(const Key('editor.account')));
    await tester.pump();
    tester.testTextInput.enterText('acme');
    // Account, region, service name, key file, its Browse button, session.
    for (var i = 0; i < 5; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('editor.session_minutes')), findsOneWidget);

    await tester.tap(find.text('Browse'));
    await tester.pumpAndSettle();
    expect(m.value('key_file'), '/picked');
    await tester.tap(find.byKey(const Key('editor.region')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('America').last);
    await tester.pumpAndSettle();
    expect(options(m.settings()), <String, String>{'account': 'acme', 'key_file': '/picked', 'region': 'us', 'session': 'true'});
    expect(m.check(), isFalse, reason: 'the service name is missing');
    await tester.pumpAndSettle();
    expect(find.text('Service name is required.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

class _Dialogs extends FileDialogs {
  const _Dialogs();

  @override
  Future<String?> openLocation({required String label, List<String> extensions = const <String>[]}) async => '/picked';
}
