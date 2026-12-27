import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart';
import '../app/scope.dart';
import '../engine/engine.dart';
import '../platform/file_dialogs.dart';
import 'connections_controller.dart';
import 'driver_catalog.dart';
import 'driver_form.dart';
import 'driver_picker.dart';

/// Preset colours for connection colour coding: `#RRGGBB` and its name.
const List<(String, String)> connectionColors = <(String, String)>[
  ('#E5484D', 'Red'),
  ('#F76B15', 'Orange'),
  ('#FFC53D', 'Yellow'),
  ('#46A758', 'Green'),
  ('#0090FF', 'Blue'),
  ('#8E4EC6', 'Purple'),
  ('#6E6E6E', 'Gray'),
];

Color? parseConnectionColor(String? hex) {
  if (hex == null || !hex.startsWith('#') || hex.length != 7) {
    return null;
  }
  final v = int.tryParse(hex.substring(1), radix: 16);
  return v == null ? null : Color(0xFF000000 | v);
}

/// Ask for a single line of text. Returns null on cancel.
Future<String?> askText(
  BuildContext context, {
  required String title,
  String label = 'Name',
  String initial = '',
  bool obscure = false,
  String confirm = 'OK',
}) {
  return showDialog<String>(context: context, builder: (_) => _TextPromptDialog(title, label, initial, obscure, confirm));
}

/// Ask for a new passphrase twice. Returns null when cancelled, when it is
/// shorter than 8 characters or when the two entries differ; the user is
/// told why.
Future<String?> askNewPassphrase(BuildContext context, ConnectionsController ctl, String title, String confirm) async {
  final pass = await askText(context, title: title, label: 'Passphrase (at least 8 characters)', obscure: true, confirm: confirm);
  if (pass == null || !context.mounted) {
    return null;
  }
  if (pass.characters.length < 8) {
    ctl.app.notify('The passphrase must be at least 8 characters long.', isError: true);
    return null;
  }
  final again = await askText(context, title: 'Repeat the passphrase', label: 'Passphrase', obscure: true, confirm: confirm);
  if (again == null) {
    return null;
  }
  if (again != pass) {
    ctl.app.notify('The passphrases do not match.', isError: true);
    return null;
  }
  return pass;
}

/// Owns the text controller so it is disposed after the closing animation,
/// not while the field is still on screen.
class _TextPromptDialog extends StatefulWidget {
  const _TextPromptDialog(this.title, this.label, this.initial, this.obscure, this.confirm);

  final String title;
  final String label;
  final String initial;
  final bool obscure;
  final String confirm;

  @override
  State<_TextPromptDialog> createState() => _TextPromptDialogState();
}

class _TextPromptDialogState extends State<_TextPromptDialog> {
  late final TextEditingController _ctl = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => HdsDialog(
    title: widget.title,
    width: HdsSize.dialogSm,
    actions: <Widget>[
      OutlinedButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
      FilledButton(onPressed: () => Navigator.of(context).pop(_ctl.text), child: Text(widget.confirm)),
    ],
    content: HdsField(
      label: widget.label,
      child: TextField(
        controller: _ctl,
        autofocus: true,
        obscureText: widget.obscure,
        onSubmitted: (String v) => Navigator.of(context).pop(v),
      ),
    ),
  );
}

/// Asks before an action that cannot simply be undone. [destructive] draws
/// the button in the colour for deleting; the default "Delete" always has it.
Future<bool> confirmAction(
  BuildContext context, {
  required String title,
  required String message,
  String confirm = 'Delete',
  bool? destructive,
}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (BuildContext context) => HdsDialog(
      title: title,
      actions: <Widget>[
        OutlinedButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
        FilledButton(
          style: destructive ?? confirm == 'Delete' ? HdsButtons.destructive(context) : null,
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(confirm),
        ),
      ],
      content: Text(message),
    ),
  );
  return ok ?? false;
}

/// Connect, asking for a password or for the credential file passphrase
/// when needed. Returns true when connected.
Future<bool> connectFlow(BuildContext context, ConnectionsController ctl, String id) async {
  var result = await ctl.connect(id);
  for (var attempt = 0; attempt < 3; attempt++) {
    if (!context.mounted) {
      return false;
    }
    switch (result.status) {
      case ConnectStatus.connected:
        return true;
      case ConnectStatus.vaultLocked:
        final pass = await askText(context, title: 'Unlock credential file', label: 'Master passphrase', obscure: true, confirm: 'Unlock');
        if (pass == null) {
          return false;
        }
        final err = await ctl.unlockCredentialFile(pass);
        if (err != null) {
          ctl.app.notify(err, isError: true);
          continue;
        }
        result = await ctl.connect(id);
      case ConnectStatus.passwordRequired:
        final pw = await askText(
          context,
          title: 'Password for ${ctl.profile(id)?.name ?? 'connection'}',
          label: 'Password',
          obscure: true,
          confirm: 'Connect',
        );
        if (pw == null) {
          return false;
        }
        result = await ctl.connect(id, password: pw);
      case ConnectStatus.failed:
        ctl.app.notify('Could not connect: ${result.message ?? 'unknown error'}', isError: true);
        return false;
    }
  }
  return result.status == ConnectStatus.connected;
}

/// Create or edit a connection profile. A new one starts with the choice of
/// the database type; a saved one keeps its type, because its password
/// belongs to that server.
class ConnectionEditorDialog extends StatefulWidget {
  const ConnectionEditorDialog({super.key, required this.controller, this.existing, this.folderId});

  final ConnectionsController controller;
  final ConnectionProfileDto? existing;
  final String? folderId;

  static Future<ConnectionProfileDto?> show(
    BuildContext context,
    ConnectionsController controller, {
    ConnectionProfileDto? existing,
    String? folderId,
  }) => showDialog<ConnectionProfileDto>(
    context: context,
    builder: (_) => ConnectionEditorDialog(controller: controller, existing: existing, folderId: folderId),
  );

  @override
  State<ConnectionEditorDialog> createState() => _ConnectionEditorDialogState();
}

/// What a connection test ran with. Its result says nothing about others.
class _Tested {
  const _Tested(this.settings, this.password, this.savedPassword);

  final ConnectionSettingsDto settings;
  final String password;
  final bool savedPassword;

  bool sameAs(_Tested o) => sameSettings(settings, o.settings) && password == o.password && savedPassword == o.savedPassword;
}

class _ConnectionEditorDialogState extends State<ConnectionEditorDialog> {
  late final ConnectionsController ctl = widget.controller;
  final GlobalKey _formKey = GlobalKey();
  final name = TextEditingController();
  final password = TextEditingController();
  final tags = TextEditingController();
  final description = TextEditingController();

  /// Null until a type was chosen.
  DriverFormModel? _form;

  /// The first step: choosing the type, now [_picked].
  bool _choosing = false;
  String? _picked;
  bool favorite = false;
  String? color;
  String? folderId;
  bool savePassword = false;

  /// The password is typed, not the saved one.
  bool changePassword = false;
  late String passwordStore;
  bool _showAdvanced = false;

  /// Password errors are shown once the user has tried to test or save.
  bool _triedTest = false;
  bool _triedSave = false;
  _Tested? _tested;
  TestResultDto? testResult;
  bool testing = false;
  bool saving = false;

  /// Why the engine refused to save. Notifications are behind the dialog.
  String? _saveError;

  /// A saved connection keeps its type, unless its settings cannot be read.
  bool get _typeIsFixed => widget.existing?.settings != null;

  @override
  void initState() {
    super.initState();
    passwordStore = ctl.credentials?.recommendedStore ?? 'os';
    folderId = widget.existing?.folderId ?? widget.folderId;
    final e = widget.existing;
    if (e != null) {
      name.text = e.name;
      favorite = e.favorite;
      color = e.color;
      tags.text = e.tags.join(', ');
      description.text = e.description;
      savePassword = _hasSavedPassword;
      if (savePassword) {
        passwordStore = e.passwordStorage;
      }
    }
    final s = e?.settings;
    final d = s == null ? null : ctl.driver(s.driver);
    if (d == null) {
      _choosing = true;
      _picked = ctl.drivers.firstOrNull?.token;
    } else {
      _form = DriverFormModel(d, existing: s)..addListener(_changed);
    }
    password.addListener(_changed);
  }

  @override
  void dispose() {
    _form?.dispose();
    for (final c in <TextEditingController>[name, password, tags, description]) {
      c.dispose();
    }
    super.dispose();
  }

  // ---- the type ---------------------------------------------------------------

  void _continue() {
    final d = ctl.driver(_picked ?? '');
    if (d == null) {
      return;
    }
    final old = _form;
    if (old?.driver.token != d.token) {
      password.clear();
      _form = DriverFormModel(d, previous: old)..addListener(_changed);
      _triedTest = false;
      _triedSave = false;
      if (old != null) {
        old.removeListener(_changed);
        // Its fields are still on the screen until the next frame.
        WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      }
    }
    _choosing = false;
    _changed();
  }

  void _chooseType() => setState(() {
    _picked = _form?.driver.token;
    _choosing = true;
  });

  // ---- the password -----------------------------------------------------------

  bool get _hasSavedPassword => (widget.existing?.passwordStorage ?? 'none') != 'none';

  /// Whether the settings still send the password to the place it was saved
  /// for. That is the engine's rule, and it refuses both to test and to keep
  /// the saved password otherwise.
  bool get _sameEndpoint {
    final s = widget.existing?.settings;
    return s != null && ctl.engine.sameCredentialEndpoint(s, _form!.settings());
  }

  bool get _usesSavedPassword => _hasSavedPassword && !changePassword && _sameEndpoint;

  /// The saved password stays as it is, in the vault it is in.
  bool get _keepsPassword => _usesSavedPassword && widget.existing!.passwordStorage == passwordStore;

  PasswordAction get _passwordAction {
    if (!savePassword || _form!.authMethod?.secretLabel == null) {
      return _hasSavedPassword ? PasswordAction.clear : PasswordAction.keep;
    }
    return _keepsPassword ? PasswordAction.keep : PasswordAction.save;
  }

  /// "password", "access token", as the sign-in method calls it.
  String get _secretName {
    final label = _form!.authMethod?.secretLabel ?? 'Password';
    // Not "aPI key".
    final word = label.length > 1 && label[1] == label[1].toUpperCase();
    return word ? label : '${label[0].toLowerCase()}${label.substring(1)}';
  }

  String? get _passwordError {
    final method = _form!.authMethod;
    if (method?.secretLabel == null || password.text.isNotEmpty) {
      return null;
    }
    if (_triedSave && _passwordAction == PasswordAction.save) {
      final again = _hasSavedPassword && !changePassword ? ' again' : '';
      return 'Type the $_secretName$again, or clear "Save $_secretName".';
    }
    return _triedTest && method!.secretRequired && !_usesSavedPassword ? '${method.secretLabel} is required.' : null;
  }

  // ---- testing and saving -------------------------------------------------------

  /// Something was typed or chosen: a result for other settings goes, also
  /// one that is still to come.
  void _changed() {
    if (password.text.isNotEmpty) {
      changePassword = true;
    }
    _saveError = null;
    if (_tested != null && !_tested!.sameAs(_now)) {
      _tested = null;
      testResult = null;
      testing = false;
    }
    setState(() {});
  }

  _Tested get _now => _Tested(_form!.settings(), password.text, _usesSavedPassword);

  /// Whether the form can be used; otherwise the first error is shown.
  bool _check() {
    final ok = _form!.check() && _passwordError == null;
    if (!ok) {
      final advanced = _form!.visible(FieldGroupDto.advanced);
      _showAdvanced = _showAdvanced || advanced.any((DriverFieldDto f) => _form!.errors.containsKey(f.key));
      WidgetsBinding.instance.addPostFrameCallback((_) => _revealError());
    }
    setState(() {});
    return ok;
  }

  void _revealError() {
    Element? first;
    void visit(Element e) {
      if (first == null) {
        final w = e.widget;
        w is HdsField && w.error != null ? first = e : e.visitChildren(visit);
      }
    }

    if (mounted) {
      _formKey.currentContext?.visitChildElements(visit);
      if (first != null) {
        Scrollable.ensureVisible(first!, alignment: 0.2);
      }
    }
  }

  Future<void> _test() async {
    _triedTest = true;
    if (!_check()) {
      return;
    }
    final run = _now;
    setState(() {
      _tested = run;
      testing = true;
      testResult = null;
    });
    TestResultDto result;
    try {
      result = await ctl.test(
        run.settings,
        password: run.savedPassword ? null : run.password,
        profileId: run.savedPassword ? widget.existing!.id : null,
      );
    } catch (e) {
      result = TestResultDto(
        ok: false,
        serverVersion: '',
        currentDatabase: '',
        elapsedMs: 0,
        errorKind: 'config',
        message: describeError(e),
      );
    }
    if (mounted && identical(run, _tested)) {
      setState(() {
        testing = false;
        testResult = result;
      });
    }
  }

  Future<void> _save() async {
    _triedSave = true;
    if (!_check()) {
      return;
    }
    final form = _form!;
    if (name.text.trim().isEmpty) {
      name.text = form.suggestedName;
    }
    final action = _passwordAction;
    setState(() {
      saving = true;
      _saveError = null;
    });
    final saved = await ctl.save(
      SaveConnectionRequest(
        id: widget.existing?.id,
        name: name.text.trim(),
        folderId: folderId,
        settings: form.settings(),
        color: color,
        favorite: favorite,
        tags: tags.text.split(',').map((String t) => t.trim()).where((String t) => t.isNotEmpty).toList(),
        description: description.text,
        passwordAction: action,
        password: action == PasswordAction.save ? password.text : null,
        passwordStore: passwordStore,
      ),
    );
    if (!mounted) {
      return;
    }
    if (saved != null) {
      Navigator.of(context).pop(saved);
    } else {
      setState(() {
        saving = false;
        _saveError = ctl.saveError;
      });
    }
  }

  // ---- the view -------------------------------------------------------------------

  String get _title => widget.existing == null ? 'New connection' : 'Edit connection';

  @override
  Widget build(BuildContext context) {
    final form = _form;
    return _choosing || form == null ? _typeStep(context) : _formStep(context, form);
  }

  Widget _typeStep(BuildContext context) => HdsDialog(
    title: _title,
    width: 760,
    scrollable: false,
    actions: <Widget>[
      OutlinedButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
      FilledButton(key: const Key('editor.continue'), onPressed: _picked == null ? null : _continue, child: const Text('Continue')),
    ],
    content: SizedBox(
      height: 420,
      child: DriverPicker(
        drivers: ctl.drivers,
        selected: _picked,
        onSelected: (String? token) => setState(() => _picked = token),
        onConfirm: _continue,
      ),
    ),
  );

  Widget _formStep(BuildContext context, DriverFormModel form) => HdsDialog(
    title: _title,
    width: HdsSize.dialogLg,
    scrollable: false,
    closable: !saving,
    leadingActions: <Widget>[
      OutlinedButton(key: const Key('editor.test'), onPressed: testing || saving ? null : _test, child: const Text('Test connection')),
    ],
    actions: <Widget>[
      OutlinedButton(onPressed: saving ? null : () => Navigator.of(context).pop(), child: const Text('Cancel')),
      FilledButton(key: const Key('editor.save'), onPressed: saving ? null : _save, child: const Text('Save')),
    ],
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Flexible(
          child: SingleChildScrollView(key: _formKey, primary: false, child: _fields(context, form)),
        ),
        // Outside the scrolled part, so the answer is seen from any field.
        if (testing)
          const Padding(
            padding: EdgeInsets.only(top: HdsSpace.lg),
            child: HdsActivityBar(),
          ),
        if (testResult != null) _ResultView.test(testResult!),
        if (_saveError case final String reason) _ResultView(key: const Key('editor.saveError'), ok: false, text: reason),
      ],
    ),
  );

  Widget _section(String title) => Padding(
    padding: const EdgeInsets.only(top: HdsSpace.md, bottom: HdsSpace.lg),
    child: Semantics(header: true, child: Text(title, style: context.text.titleSmall)),
  );

  Widget _gap(Widget child) => Padding(
    padding: const EdgeInsets.only(bottom: HdsSpace.lg),
    child: child,
  );

  Widget _fields(BuildContext context, DriverFormModel form) {
    final d = form.driver;
    final dialogs = AppScope.of(context).dialogs;
    final signIn = form.visible(FieldGroupDto.signIn);
    final advanced = form.visible(FieldGroupDto.advanced);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _typeHeader(context, d),
        const SizedBox(height: HdsSpace.lg),
        _gap(
          HdsField(
            label: 'Connection name',
            child: TextField(
              key: const Key('editor.name'),
              controller: name,
              autofocus: true,
              decoration: InputDecoration(hintText: form.suggestedName),
            ),
          ),
        ),
        _section(d.fileBased ? 'Database file' : 'Server'),
        DriverFieldsView(model: form, group: FieldGroupDto.server, dialogs: dialogs),
        if (signIn.isNotEmpty || d.authMethods.isNotEmpty) ...<Widget>[
          _section('Sign in'),
          if (d.authMethods.length > 1) _gap(_authMethod(form)),
          DriverFieldsView(model: form, group: FieldGroupDto.signIn, dialogs: dialogs),
          if (form.authMethod?.secretLabel case final String label) ..._password(context, label),
        ],
        if (d.tlsModes.isNotEmpty) ..._tls(context, form, dialogs),
        if (advanced.isNotEmpty) ...<Widget>[
          _advancedHeader(context),
          if (_showAdvanced) DriverFieldsView(model: form, group: FieldGroupDto.advanced, dialogs: dialogs),
        ],
        ..._options(form),
        ..._organization(context),
      ],
    );
  }

  Widget _typeHeader(BuildContext context, DriverInfoDto d) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      Row(
        children: <Widget>[
          Icon(driverIcon(d), size: HdsSize.iconLg, color: context.hds.textMuted),
          const SizedBox(width: HdsSpace.md),
          Expanded(
            child: Row(
              children: <Widget>[
                Flexible(
                  child: Text(d.label, key: const Key('editor.type'), overflow: TextOverflow.ellipsis, style: context.text.titleSmall),
                ),
                const SizedBox(width: HdsSpace.md),
                StatusBadge(label: supportLabel(d.support.level), tone: supportTone(d.support.level)),
              ],
            ),
          ),
          if (!_typeIsFixed)
            TextButton(
              key: const Key('editor.changeType'),
              onPressed: saving ? null : _chooseType,
              child: const Text('Change', semanticsLabel: 'Change the database type'),
            ),
        ],
      ),
      if (d.support.level != SupportLevelDto.tested)
        Padding(
          padding: const EdgeInsets.only(top: HdsSpace.xs),
          child: Text(supportDetails(d), style: context.text.bodySmall?.copyWith(color: context.hds.textMuted)),
        ),
    ],
  );

  Widget _authMethod(DriverFormModel form) => HdsField(
    label: 'Sign-in method',
    helper: (form.authMethod?.help ?? '').isEmpty ? null : form.authMethod!.help,
    child: DropdownButtonFormField<String>(
      key: const Key('editor.auth'),
      isExpanded: true,
      initialValue: form.auth,
      items: <DropdownMenuItem<String>>[
        for (final m in form.driver.authMethods)
          DropdownMenuItem<String>(
            value: m.token,
            child: Text(
              m.support == SupportLevelDto.tested ? m.label : '${m.label} (${supportLabel(m.support).toLowerCase()})',
              overflow: TextOverflow.ellipsis,
            ),
          ),
        if (form.authMethod == null)
          DropdownMenuItem<String>(
            value: form.auth,
            child: Text(form.auth, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: (String? v) => form.auth = v ?? form.auth,
    ),
  );

  List<Widget> _password(BuildContext context, String label) {
    final cred = ctl.credentials;
    final warning = context.text.bodySmall?.copyWith(color: context.hds.warning);
    final keeps = _keepsPassword && savePassword;
    return <Widget>[
      if (keeps)
        _gap(
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '$label saved in ${passwordStore == 'os' ? cred?.osVaultName ?? 'the OS vault' : 'the encrypted credential file'}.',
                  key: const Key('editor.passwordSaved'),
                ),
              ),
              TextButton(
                key: const Key('editor.changePassword'),
                onPressed: () {
                  changePassword = true;
                  _changed();
                },
                child: Text('Change', semanticsLabel: 'Change the saved $_secretName'),
              ),
            ],
          ),
        )
      else
        _gap(
          FormTextField(
            fieldKey: const Key('editor.password'),
            label: label,
            controller: password,
            obscure: true,
            required: _form!.authMethod!.secretRequired,
            helper: _hasSavedPassword && !_sameEndpoint
                ? 'The server, sign-in or TLS settings changed. The saved $_secretName is only sent to the server it was saved for.'
                : null,
            error: _passwordError,
          ),
        ),
      _gap(
        CheckboxListTile(
          key: const Key('editor.savePassword'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: savePassword,
          onChanged: (bool? v) => setState(() => savePassword = v ?? false),
          title: Text('Save $_secretName'),
          subtitle: const Text('Stored in a credential vault, never in plain text. Otherwise you are asked on connect.'),
        ),
      ),
      if (savePassword)
        _gap(
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: SegmentedButton<String>(
              showSelectedIcon: false,
              segments: <ButtonSegment<String>>[
                ButtonSegment<String>(value: 'os', enabled: cred?.osVaultAvailable ?? false, label: Text(cred?.osVaultName ?? 'OS vault')),
                const ButtonSegment<String>(value: 'file', label: Text('Encrypted file')),
              ],
              selected: <String>{passwordStore},
              onSelectionChanged: (Set<String> v) => setState(() => passwordStore = v.first),
            ),
          ),
        ),
      if (savePassword && passwordStore == 'file' && !(cred?.fileVaultUnlocked ?? false))
        _gap(
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  (cred?.fileVaultExists ?? false) ? 'The credential file is locked.' : 'No encrypted credential file exists yet.',
                  style: warning,
                ),
              ),
              TextButton(
                onPressed: () async {
                  await credentialFileFlow(context, ctl);
                  if (mounted) {
                    setState(() {});
                  }
                },
                child: Text((cred?.fileVaultExists ?? false) ? 'Unlock…' : 'Create…'),
              ),
            ],
          ),
        ),
    ];
  }

  List<Widget> _tls(BuildContext context, DriverFormModel form, FileDialogs dialogs) {
    final modes = form.driver.tlsModes;
    Widget file(TextEditingController c, String label, {String? helper, String? error, String? key}) => _gap(
      FormTextField(
        fieldKey: key == null ? null : Key('editor.$key'),
        label: label,
        controller: c,
        helper: helper,
        error: error,
        trailing: BrowseButton(dialogs: dialogs, controller: c, label: label),
      ),
    );
    return <Widget>[
      _section('TLS'),
      _gap(
        HdsField(
          key: ValueKey<String>('tls.${form.driver.token}'),
          label: 'Mode',
          child: DropdownButtonFormField<TlsModeDto>(
            key: const Key('editor.tls'),
            isExpanded: true,
            initialValue: form.tlsMode,
            items: <DropdownMenuItem<TlsModeDto>>[
              for (final m in <TlsModeDto>{...modes, form.tlsMode})
                DropdownMenuItem<TlsModeDto>(
                  value: m,
                  enabled: modes.contains(m),
                  child: Text(tlsModeLabel(m), overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (TlsModeDto? v) => form.tlsMode = v ?? form.tlsMode,
          ),
        ),
      ),
      if (form.unverifiedServer)
        _gap(
          Text(
            form.tlsMode == TlsModeDto.disable
                ? 'The password and data travel unencrypted, and the server\'s identity is not checked.'
                : 'The server\'s identity is not checked: anyone on the network path can pose as it and receive the password.',
            key: const Key('editor.tlsWarning'),
            style: context.text.bodySmall?.copyWith(color: context.hds.danger),
          ),
        ),
      if (form.tlsMode != TlsModeDto.disable) ...<Widget>[
        file(form.caPath, 'CA certificate (PEM)', helper: form.driver.caHint.isEmpty ? null : form.driver.caHint, key: 'ca'),
        file(form.certPath, 'Client certificate (PEM)', error: form.errorFor(DriverFormModel.certKey), key: DriverFormModel.certKey),
        file(form.keyPath, 'Client key (PEM)', error: form.errorFor(DriverFormModel.keyKey), key: DriverFormModel.keyKey),
      ],
      DriverFieldsView(model: form, group: FieldGroupDto.tls, dialogs: dialogs),
    ];
  }

  Widget _advancedHeader(BuildContext context) => _gap(
    MergeSemantics(
      child: Semantics(
        expanded: _showAdvanced,
        child: HdsPressable(
          key: const Key('editor.advanced'),
          onPressed: () => setState(() => _showAdvanced = !_showAdvanced),
          padding: const EdgeInsets.symmetric(vertical: HdsSpace.xs),
          child: Row(
            children: <Widget>[
              Icon(_showAdvanced ? Icons.expand_more : Icons.chevron_right, size: HdsSize.iconMd, color: context.hds.textMuted),
              const SizedBox(width: HdsSpace.xs),
              Text('Advanced', style: context.text.titleSmall),
            ],
          ),
        ),
      ),
    ),
  );

  List<Widget> _options(DriverFormModel form) => <Widget>[
    _section('Options'),
    _gap(
      SwitchListTile(
        key: const Key('editor.readOnly'),
        dense: true,
        contentPadding: EdgeInsets.zero,
        value: form.readOnly,
        onChanged: (bool v) => form.readOnly = v,
        title: const Text('Read-only'),
        subtitle: Text(readOnlyDetails(form.driver.readOnly)),
      ),
    ),
    _gap(
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (!form.driver.fileBased) ...<Widget>[
            Expanded(
              child: FormTextField(
                fieldKey: const Key('editor.${DriverFormModel.connectTimeoutKey}'),
                label: 'Connect timeout (seconds)',
                controller: form.connectTimeout,
                error: form.errorFor(DriverFormModel.connectTimeoutKey),
              ),
            ),
            const SizedBox(width: HdsSpace.lg),
          ],
          Expanded(
            child: FormTextField(
              fieldKey: const Key('editor.${DriverFormModel.queryTimeoutKey}'),
              label: 'Query timeout (seconds)',
              controller: form.queryTimeout,
              helper: '0 for no limit',
              error: form.errorFor(DriverFormModel.queryTimeoutKey),
            ),
          ),
        ],
      ),
    ),
  ];

  List<Widget> _organization(BuildContext context) => <Widget>[
    _section('Organization'),
    _gap(
      HdsField(
        label: 'Folder',
        child: DropdownButtonFormField<String?>(
          isExpanded: true,
          initialValue: folderId,
          items: <DropdownMenuItem<String?>>[
            const DropdownMenuItem<String?>(child: Text('(none)')),
            for (final f in ctl.folders)
              DropdownMenuItem<String?>(
                value: f.id,
                child: Text(ctl.folderPath(f.id), overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: (String? v) => setState(() => folderId = v),
        ),
      ),
    ),
    _gap(
      Row(
        children: <Widget>[
          Expanded(
            child: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: HdsSpace.xs,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(right: HdsSpace.xs),
                  child: Text('Color', style: context.text.labelMedium),
                ),
                for (final (hex, label) in <(String?, String)>[(null, 'No color'), ...connectionColors]) _swatch(context, hex, label),
              ],
            ),
          ),
          ExcludeSemantics(child: Text('Favorite', style: context.text.labelMedium)),
          Checkbox(semanticLabel: 'Favorite', value: favorite, onChanged: (bool? v) => setState(() => favorite = v ?? false)),
        ],
      ),
    ),
    _gap(FormTextField(label: 'Tags', helper: 'Separated by commas', controller: tags)),
    FormTextField(label: 'Description', controller: description),
  ];

  Widget _swatch(BuildContext context, String? hex, String label) => HdsPressable(
    key: ValueKey<String>('editor.color.${hex ?? 'none'}'),
    onPressed: () => setState(() => color = hex),
    selected: color == hex,
    tooltip: label,
    semanticsLabel: label,
    padding: const EdgeInsets.all(3),
    child: Container(
      width: 20,
      height: 20,
      decoration: BoxDecoration(
        color: parseConnectionColor(hex),
        shape: BoxShape.circle,
        border: Border.all(color: color == hex ? context.hds.accent : context.hds.borderStrong, width: color == hex ? 2 : 1),
      ),
    ),
  );
}

/// The answer to a test, or why the settings could not be saved.
class _ResultView extends StatelessWidget {
  const _ResultView({super.key, required this.ok, required this.text});

  _ResultView.test(TestResultDto result)
    : this(
        ok: result.ok,
        text: result.ok
            ? <String>[
                'Connected in ${result.elapsedMs} ms',
                result.serverVersion,
                if (result.currentDatabase.isNotEmpty) 'Database: ${result.currentDatabase}',
              ].join('\n')
            : 'Connection failed (${result.errorKind ?? 'error'}): ${result.message ?? ''}',
      );

  final bool ok;
  final String text;

  @override
  Widget build(BuildContext context) {
    final color = ok ? context.hds.success : context.hds.danger;
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        margin: const EdgeInsets.only(top: HdsSpace.lg),
        padding: const EdgeInsets.all(HdsSpace.md),
        // A long message of a server scrolls; the form stays in view.
        constraints: const BoxConstraints(maxHeight: 110),
        decoration: BoxDecoration(
          border: Border.all(color: color),
          borderRadius: BorderRadius.circular(HdsRadius.md),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(ok ? Icons.check_circle_outline : Icons.error_outline, size: HdsSize.iconMd, color: color),
            const SizedBox(width: HdsSpace.md),
            Expanded(child: SingleChildScrollView(primary: false, child: SelectableText(text))),
          ],
        ),
      ),
    );
  }
}

/// Create or unlock the encrypted credential file.
Future<void> credentialFileFlow(BuildContext context, ConnectionsController ctl) async {
  final exists = ctl.credentials?.fileVaultExists ?? false;
  if (exists) {
    final pass = await askText(context, title: 'Unlock credential file', label: 'Master passphrase', obscure: true, confirm: 'Unlock');
    if (pass != null) {
      final err = await ctl.unlockCredentialFile(pass);
      if (err != null) {
        ctl.app.notify(err, isError: true);
      }
    }
    return;
  }
  final pass = await askNewPassphrase(context, ctl, 'Create encrypted credential file', 'Create');
  if (pass != null) {
    await ctl.createCredentialFile(pass);
  }
}
