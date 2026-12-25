import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../engine/engine.dart';
import '../platform/file_dialogs.dart';
import 'driver_catalog.dart';

/// The settings of one connection while they are being edited: the fields the
/// database type declares, the way to sign in, TLS and the time limits.
///
/// Text that cannot be used is kept and explained ([errorFor]), never turned
/// into another value. A field that is not shown for the present choices
/// keeps its text, but [settings] leaves it out.
class DriverFormModel extends ChangeNotifier {
  /// [existing] are the settings of a saved connection of this type.
  /// [previous] is the form of another type that this one replaces: what
  /// does not depend on the type is taken over.
  DriverFormModel(this.driver, {ConnectionSettingsDto? existing, DriverFormModel? previous})
    : _existing = existing,
      _readOnly = existing?.readOnly ?? previous?._readOnly ?? false,
      connectTimeout = TextEditingController(
        text: existing == null ? previous?.connectTimeout.text ?? '15' : '${existing.connectTimeoutSecs}',
      ),
      queryTimeout = TextEditingController(text: existing == null ? previous?.queryTimeout.text ?? '0' : '${existing.queryTimeoutSecs}'),
      caPath = TextEditingController(text: existing?.caCertPath),
      certPath = TextEditingController(text: existing?.clientCertPath),
      keyPath = TextEditingController(text: existing?.clientKeyPath) {
    final auth = existing?.auth ?? '';
    _auth = auth.isEmpty ? driver.authMethods.firstOrNull?.token ?? '' : auth;
    _tlsMode = existing?.tlsMode ?? _safestTls(driver);
    for (final f in driver.fields) {
      _values[f.key] = TextEditingController(text: existing == null ? f.defaultValue : settingValue(existing, f));
    }
    for (final c in _controllers) {
      c.addListener(notifyListeners);
    }
  }

  final DriverInfoDto driver;
  final ConnectionSettingsDto? _existing;
  final Map<String, TextEditingController> _values = <String, TextEditingController>{};
  final TextEditingController connectTimeout;
  final TextEditingController queryTimeout;
  final TextEditingController caPath;
  final TextEditingController certPath;
  final TextEditingController keyPath;
  late String _auth;
  late TlsModeDto _tlsMode;
  bool _readOnly;
  bool _showErrors = false;

  Iterable<TextEditingController> get _controllers => <TextEditingController>[
    ..._values.values,
    connectTimeout,
    queryTimeout,
    caPath,
    certPath,
    keyPath,
  ];

  /// A server connection starts by checking the server's certificate; weaker
  /// modes are a choice the user makes, never a default.
  static TlsModeDto _safestTls(DriverInfoDto d) {
    for (final m in <TlsModeDto>[TlsModeDto.verifyFull, TlsModeDto.require, TlsModeDto.prefer]) {
      if (d.tlsModes.contains(m)) {
        return m;
      }
    }
    return TlsModeDto.disable;
  }

  @override
  void dispose() {
    for (final c in _controllers) {
      c.dispose();
    }
    super.dispose();
  }

  // ---- values -----------------------------------------------------------------

  /// Holds the text of the field [key], also of a choice or a yes or no.
  TextEditingController controller(String key) => _values[key]!;

  String value(String key) => _values[key]?.text.trim() ?? '';

  String get auth => _auth;
  set auth(String token) {
    _auth = token;
    notifyListeners();
  }

  TlsModeDto get tlsMode => _tlsMode;
  set tlsMode(TlsModeDto mode) {
    _tlsMode = mode;
    notifyListeners();
  }

  bool get readOnly => _readOnly;
  set readOnly(bool v) {
    _readOnly = v;
    notifyListeners();
  }

  /// How the connection signs in; null when it does not (database files).
  AuthMethodDto? get authMethod => driver.authMethods.where((AuthMethodDto m) => m.token == _auth).firstOrNull;

  /// Whether the form shows [f] now; the engine's rule for required fields.
  bool shows(DriverFieldDto f) {
    final method = authMethod;
    if (f.key == SettingKeys.username && method != null && method.usernameLabel == null) {
      return false;
    }
    if (f.onlyAuth.isNotEmpty && !f.onlyAuth.contains(_auth)) {
      return false;
    }
    final when = f.visibleWhen;
    return when == null || when.values.contains(value(when.key));
  }

  List<DriverFieldDto> visible(FieldGroupDto group) => <DriverFieldDto>[
    for (final f in driver.fields)
      if (f.group == group && shows(f)) f,
  ];

  /// The user field is named as the chosen way to sign in names it.
  String labelOf(DriverFieldDto f) => f.key == SettingKeys.username ? authMethod?.usernameLabel ?? f.label : f.label;

  /// The server's identity is not checked and the host is not this computer.
  bool get unverifiedServer {
    if (driver.tlsModes.isEmpty || _tlsMode == TlsModeDto.verifyFull) {
      return false;
    }
    final h = value(SettingKeys.host).toLowerCase();
    return !(h == 'localhost' || h == '::1' || h == '[::1]' || h.startsWith('127.'));
  }

  // ---- checks -----------------------------------------------------------------

  /// Errors are shown once the user has tried to use the settings, and from
  /// then on follow the typing. Returns whether there are none.
  bool check() {
    _showErrors = true;
    notifyListeners();
    return errors.isEmpty;
  }

  /// The error to show under the field [key].
  String? errorFor(String key) => _showErrors ? errors[key] : null;

  static const String connectTimeoutKey = 'connect_timeout';
  static const String queryTimeoutKey = 'query_timeout';
  static const String certKey = 'client_cert';
  static const String keyKey = 'client_key';

  /// What is wrong with the shown fields, by key.
  Map<String, String> get errors {
    final out = <String, String>{};
    for (final f in driver.fields.where(shows)) {
      final v = value(f.key);
      if (v.isEmpty) {
        if (f.required_) {
          out[f.key] = f.kind == FieldKindDto.file || f.kind == FieldKindDto.folder
              ? 'Choose a ${f.kind.name}.'
              : '${labelOf(f)} is required.';
        }
      } else if (f.kind == FieldKindDto.number && !_inRange(v, f.min, f.max)) {
        out[f.key] = _numberError(f.min, f.max);
      }
    }
    if (!driver.fileBased && !_inRange(connectTimeout.text.trim(), 1, _maxSeconds)) {
      out[connectTimeoutKey] = 'Enter 1 second or more.';
    }
    if (!_inRange(queryTimeout.text.trim(), 0, _maxSeconds)) {
      out[queryTimeoutKey] = 'Enter seconds, or 0 for no limit.';
    }
    if (driver.tlsModes.isNotEmpty && _tlsMode != TlsModeDto.disable) {
      final cert = certPath.text.trim().isNotEmpty;
      final key = keyPath.text.trim().isNotEmpty;
      if (cert && !key) {
        out[keyKey] = 'A client certificate needs its key file.';
      } else if (key && !cert) {
        out[certKey] = 'A client key needs its certificate file.';
      }
    }
    return out;
  }

  /// The engine keeps seconds in 32 bits.
  static const int _maxSeconds = 0xffffffff;

  static bool _inRange(String text, int? min, int? max) {
    // Only digits: int.tryParse also takes hexadecimal.
    final n = RegExp(r'^-?\d+$').hasMatch(text) ? int.tryParse(text) : null;
    return n != null && (min == null || n >= min) && (max == null || n <= max);
  }

  static String _numberError(int? min, int? max) => switch ((min, max)) {
    (final int a, final int b) => 'Enter a whole number from $a to $b.',
    (final int a, null) => 'Enter a whole number, $a or more.',
    (null, final int b) => 'Enter a whole number, $b or less.',
    _ => 'Enter a whole number.',
  };

  static int _number(String text, int max) => _inRange(text.trim(), 0, max) ? int.parse(text.trim()) : 0;

  // ---- the result ---------------------------------------------------------------

  /// The settings as the engine takes them. Compare or send them only after
  /// [check]: a number that cannot be read is 0 here.
  ConnectionSettingsDto settings() {
    final s = _existing;
    final fields = <String, DriverFieldDto>{for (final f in driver.fields) f.key: f};
    // A setting this type has no field for stays as it was.
    String reserved(String key, String? kept) {
      final f = fields[key];
      return f == null ? kept ?? '' : (shows(f) ? value(key) : '');
    }

    final before = <String, String>{for (final o in s?.options ?? const <OptionDto>[]) o.key: o.value};
    final options = <String, String>{
      for (final MapEntry<String, String>(:key, :value) in before.entries)
        if (!fields.containsKey(key)) key: value,
    };
    for (final f in driver.fields) {
      if (SettingKeys.reserved.contains(f.key) || !shows(f)) {
        continue;
      }
      final v = value(f.key);
      // A default is stored only when it was before, so opening and saving a
      // connection changes nothing. A cleared text says "none", not "default".
      if (before.containsKey(f.key) || v != f.defaultValue) {
        options[f.key] = v;
      }
    }
    // Without TLS its files are not shown: those saved before stay.
    String tlsFile(TextEditingController c, String? kept) => _tlsMode == TlsModeDto.disable ? kept ?? '' : c.text.trim();
    final keys = options.keys.toList()..sort();
    final port = fields[SettingKeys.port];
    return ConnectionSettingsDto(
      driver: driver.token,
      host: reserved(SettingKeys.host, s?.host),
      port: port == null ? s?.port ?? driver.defaultPort : (shows(port) ? _number(value(SettingKeys.port), 65535) : 0),
      database: reserved(SettingKeys.database, s?.database),
      username: fields[SettingKeys.username] == null
          ? s?.username ?? ''
          : (shows(fields[SettingKeys.username]!) ? controller(SettingKeys.username).text : ''),
      filePath: reserved(SettingKeys.filePath, s?.filePath),
      tlsMode: _tlsMode,
      caCertPath: tlsFile(caPath, s?.caCertPath),
      clientCertPath: tlsFile(certPath, s?.clientCertPath),
      clientKeyPath: tlsFile(keyPath, s?.clientKeyPath),
      readOnly: _readOnly,
      connectTimeoutSecs: _number(connectTimeout.text, _maxSeconds),
      queryTimeoutSecs: _number(queryTimeout.text, _maxSeconds),
      auth: s != null && s.auth.isEmpty && _auth == driver.authMethods.firstOrNull?.token ? '' : _auth,
      options: <OptionDto>[for (final k in keys) OptionDto(key: k, value: options[k]!)],
    );
  }

  /// A name for a connection the user did not name.
  String get suggestedName {
    final file = value(SettingKeys.filePath);
    if (file.isNotEmpty) {
      return file.split(RegExp(r'[\\/]')).last;
    }
    final place = <String>[
      if (_values.containsKey(SettingKeys.host))
        value(SettingKeys.host)
      else
        driver.fields.where((DriverFieldDto f) => f.endpoint && shows(f)).map((DriverFieldDto f) => value(f.key)).firstOrNull ?? '',
      value(SettingKeys.database),
    ].where((String v) => v.isNotEmpty);
    return place.isEmpty ? driver.label : place.join('/');
  }
}

/// The key of a field's control. Two are named as they always were.
Key driverFieldKey(String key) => Key(switch (key) {
  SettingKeys.filePath => 'editor.file',
  SettingKeys.username => 'editor.user',
  _ => 'editor.$key',
});

/// A text field with its label, help or error.
class FormTextField extends StatelessWidget {
  const FormTextField({
    super.key,
    required this.label,
    required this.controller,
    this.fieldKey,
    this.hint,
    this.helper,
    this.error,
    this.required = false,
    this.obscure = false,
    this.trailing,
  });

  final String label;
  final TextEditingController controller;

  /// Key of the [TextField] itself.
  final Key? fieldKey;
  final String? hint;
  final String? helper;
  final String? error;
  final bool required;
  final bool obscure;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => HdsField(
    label: label,
    helper: helper,
    error: error,
    required: required,
    trailing: trailing,
    child: TextField(
      key: fieldKey,
      controller: controller,
      obscureText: obscure,
      decoration: InputDecoration(hintText: hint),
    ),
  );
}

/// "Browse" for a path field. The answer is ignored when the form is gone.
class BrowseButton extends StatelessWidget {
  const BrowseButton({
    super.key,
    required this.dialogs,
    required this.controller,
    required this.label,
    this.folder = false,
    this.extensions = const <String>[],
  });

  final FileDialogs dialogs;
  final TextEditingController controller;

  /// What is chosen, for the system's dialog.
  final String label;
  final bool folder;
  final List<String> extensions;

  Future<void> _browse(BuildContext context) async {
    final path = folder ? await dialogs.folder(confirm: 'Choose') : await dialogs.openLocation(label: label, extensions: extensions);
    if (path != null && context.mounted) {
      controller.text = path;
    }
  }

  @override
  Widget build(BuildContext context) => OutlinedButton.icon(
    onPressed: () => _browse(context),
    icon: const Icon(Icons.folder_open),
    label: Text('Browse', semanticsLabel: 'Browse: $label'),
  );
}

/// Draws the fields of one group that the form shows now.
class DriverFieldsView extends StatelessWidget {
  const DriverFieldsView({super.key, required this.model, required this.group, required this.dialogs});

  final DriverFormModel model;
  final FieldGroupDto group;
  final FileDialogs dialogs;

  @override
  Widget build(BuildContext context) {
    final fields = model.visible(group);
    final rows = <Widget>[];
    for (var i = 0; i < fields.length; i++) {
      final f = fields[i];
      final next = i + 1 < fields.length ? fields[i + 1] : null;
      if (f.key == SettingKeys.host && next?.key == SettingKeys.port) {
        rows.add(
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(flex: 3, child: _field(f)),
              const SizedBox(width: HdsSpace.lg),
              Expanded(flex: 2, child: _field(next!)),
            ],
          ),
        );
        i++;
      } else {
        rows.add(_field(f));
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        for (final r in rows)
          Padding(
            padding: const EdgeInsets.only(bottom: HdsSpace.lg),
            child: r,
          ),
      ],
    );
  }

  Widget _field(DriverFieldDto f) {
    final controller = model.controller(f.key);
    final error = model.errorFor(f.key);
    final helper = f.help.isEmpty ? null : f.help;
    final id = ValueKey<String>('field.${model.driver.token}.${f.key}');
    switch (f.kind) {
      case FieldKindDto.bool:
        return CheckboxListTile(
          key: driverFieldKey(f.key),
          dense: true,
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: model.value(f.key) == 'true',
          onChanged: (bool? v) => controller.text = '${v ?? false}',
          title: Text(model.labelOf(f)),
          subtitle: helper == null ? null : Text(helper),
        );
      case FieldKindDto.choice:
        final value = model.value(f.key);
        return HdsField(
          key: id,
          label: model.labelOf(f),
          helper: helper,
          error: error,
          required: f.required_,
          child: DropdownButtonFormField<String>(
            key: driverFieldKey(f.key),
            isExpanded: true,
            initialValue: value.isEmpty ? null : value,
            items: <DropdownMenuItem<String>>[
              for (final c in f.choices)
                DropdownMenuItem<String>(
                  value: c.value,
                  child: Text(c.label, overflow: TextOverflow.ellipsis),
                ),
              // A value of another version stays visible until it is changed.
              if (value.isNotEmpty && !f.choices.any((ChoiceDto c) => c.value == value))
                DropdownMenuItem<String>(
                  value: value,
                  child: Text(value, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (String? v) => controller.text = v ?? '',
          ),
        );
      case FieldKindDto.text || FieldKindDto.number || FieldKindDto.file || FieldKindDto.folder:
        final path = f.kind == FieldKindDto.file || f.kind == FieldKindDto.folder;
        return FormTextField(
          key: id,
          fieldKey: driverFieldKey(f.key),
          label: model.labelOf(f),
          controller: controller,
          hint: f.hint.isEmpty ? null : f.hint,
          helper: helper,
          error: error,
          required: f.required_,
          trailing: path
              ? BrowseButton(
                  dialogs: dialogs,
                  controller: controller,
                  label: f.key == SettingKeys.filePath ? 'Database file' : f.label,
                  folder: f.kind == FieldKindDto.folder,
                )
              : null,
        );
    }
  }
}
