import 'dart:async';
import 'dart:io';

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart';
import '../app/relocation_controller.dart' show asSentence;
import '../app/scope.dart';
import '../connections/connection_dialogs.dart' show confirmAction;
import '../engine/engine.dart';
import '../explorer/workspace_parts.dart' show countLabel;
import '../shell/folders.dart';
import '../updates/update_dialog.dart' show formatBytes;
import 'move_report.dart';
import 'settings_card.dart';

/// Where the app keeps its files, the folder for new projects, and what
/// became of the data of an earlier version. Nothing here deletes a folder of
/// the user's.
class StorageSection extends StatefulWidget {
  const StorageSection({super.key, this.open = openFolder});

  /// Shows a folder in the desktop's file manager; false when it could not.
  final Future<bool> Function(String path) open;

  @override
  State<StorageSection> createState() => _StorageSectionState();
}

class _StorageSectionState extends State<StorageSection> {
  AppController? _app;

  /// Copies of projects that stayed when the unfinished copy was deleted.
  List<String> _kept = const <String>[];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = AppScope.of(context).app;
    if (!identical(app, _app)) {
      _app = app;
      // The engine may have finished something since the start.
      unawaited(app.refreshStorage());
    }
  }

  Future<void> _open(String path) async {
    final app = _app!;
    if (!await Directory(path).exists()) {
      app.notify('$path does not exist yet. It is made when it is needed.');
    } else if (!await widget.open(path)) {
      app.notify('$path could not be opened.', isError: true);
    }
  }

  Future<void> _change() async {
    final dir = await AppScope.of(context).dialogs.folder(confirm: 'Use this folder');
    if (dir != null && mounted) {
      await _app!.setProjectsDir(dir);
    }
  }

  Future<void> _tryAgain() async {
    if (await _app!.retryRelocationAtNextStart()) {
      _app!.notify('The move is offered again when handuFORGE starts next.');
    }
  }

  Future<void> _startOver() async {
    final ok = await confirmAction(
      context,
      title: 'Delete the unfinished copy?',
      message:
          'What earlier attempts copied is deleted, and the next one begins anew. The old folder and your projects in it are '
          'not touched.',
      confirm: 'Delete the copy',
      destructive: true,
    );
    if (!ok || !mounted) {
      return;
    }
    final kept = await _app!.relocationStartOver();
    if (kept != null && mounted) {
      setState(() => _kept = kept);
      _app!.notify('The unfinished copy was deleted. The move is offered when handuFORGE starts next.');
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: _app!, builder: (BuildContext context, _) => _build(context, _app!));

  Widget _build(BuildContext context, AppController app) {
    final s = app.storage;
    final muted = context.text.bodySmall?.copyWith(color: context.hds.textMuted);
    return SettingsCard(
      title: 'Storage',
      icon: Icons.folder_outlined,
      description: 'Where handuFORGE keeps your data. It is outside the installation, so an upgrade does not touch it.',
      children: <Widget>[
        if (s == null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: HdsSpace.md),
            child: Row(
              children: <Widget>[
                const Expanded(child: Text('The folders could not be read.')),
                OutlinedButton(onPressed: () => unawaited(app.refreshStorage()), child: const Text('Try again')),
              ],
            ),
          )
        else ...<Widget>[
          if (s.usingOldFolder) _oldFolderInUse(context, s) else if (s.lastProblem != null) _warning(context, asSentence(s.lastProblem!)),
          _projects(s, app),
          // Earlier versions kept several of them in one folder.
          for (final (i, (label, path)) in _folders(s).indexed) _folder(label, path, divider: i < _folders(s).length - 1),
          for (final path in s.alsoFound) _folder('Data of an earlier version, not used', path),
          const SizedBox(height: HdsSpace.sm),
          Text('Before the app upgrades its databases it makes a backup, and a failure never deletes the original.', style: muted),
          if (s.relocation case final RelocationReceiptDto r) ..._moved(context, r),
        ],
        const SizedBox(height: HdsSpace.md),
      ],
    );
  }

  static List<(String, String)> _folders(StorageInfoDto s) {
    final seen = <String>{};
    return <(String, String)>[
      for (final f in <(String, String)>[
        ('Application data', s.dataDir),
        ('Settings', s.configDir),
        ('State of the app', s.stateDir),
        ('Logs (local only)', s.logDir),
        ('Cache', s.cacheDir),
        ('Python environments', s.pythonEnvsDir),
        ('Private copies of Python', s.runtimesDir),
      ])
        if (seen.add(f.$2)) f,
    ];
  }

  Widget _projects(StorageInfoDto s, AppController app) => SettingRow(
    key: const ValueKey<String>('storage-projects'),
    title: 'Folder for new projects',
    description: s.isOverride
        ? '${s.projectsDir}\nThe folders were given when handuFORGE was started, so they cannot be changed here.'
        : s.usingOldFolder
        ? '${s.projectsDir}\nIt can be changed once your data is in its new folder.'
        : '${s.projectsDir}\nProjects that exist stay where they are.',
    control: Wrap(
      spacing: HdsSpace.md,
      children: <Widget>[
        TextButton(
          key: const ValueKey<String>('storage-open-projects'),
          onPressed: () => unawaited(_open(s.projectsDir)),
          child: const Text('Open'),
        ),
        if (!s.isOverride) ...<Widget>[
          if (!s.projectsDirIsDefault)
            TextButton(
              key: const ValueKey<String>('storage-projects-default'),
              onPressed: s.usingOldFolder || app.busy ? null : () => unawaited(app.setProjectsDir(null)),
              child: const Text('Use default'),
            ),
          OutlinedButton(
            key: const ValueKey<String>('storage-projects-change'),
            onPressed: s.usingOldFolder || app.busy ? null : () => unawaited(_change()),
            child: const Text('Change…'),
          ),
        ],
      ],
    ),
  );

  Widget _folder(String label, String path, {bool divider = true}) => SettingRow(
    title: label,
    description: path,
    divider: divider,
    control: TextButton(
      key: ValueKey<String>('storage-open-$path'),
      onPressed: () => unawaited(_open(path)),
      child: Text('Open', semanticsLabel: 'Open $label'),
    ),
  );

  Widget _warning(BuildContext context, String text, {String id = 'storage-warning'}) => Padding(
    key: ValueKey<String>(id),
    padding: const EdgeInsets.symmetric(vertical: HdsSpace.md),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Icon(Icons.warning_amber, size: HdsSize.iconMd, color: context.hds.warning),
        const SizedBox(width: HdsSpace.md),
        Expanded(child: SelectableText(text)),
      ],
    ),
  );

  Widget _oldFolderInUse(BuildContext context, StorageInfoDto s) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      _warning(
        context,
        'The data of an earlier version is used where it is. handuFORGE offers to move it to its new folder each time it starts.'
        '${s.lastProblem == null ? '' : '\nThe last attempt did not work: ${asSentence(s.lastProblem!)}'}',
      ),
      if (_kept.isNotEmpty)
        _warning(context, 'These copies of projects stay, because they may have been used since:\n${_kept.join('\n')}', id: 'storage-kept'),
      if (s.lastProblem != null)
        Wrap(
          spacing: HdsSpace.md,
          runSpacing: HdsSpace.sm,
          children: <Widget>[
            OutlinedButton(
              key: const ValueKey<String>('storage-try-again'),
              onPressed: () => unawaited(_tryAgain()),
              child: const Text('Try again at next start'),
            ),
            OutlinedButton(
              key: const ValueKey<String>('storage-start-over'),
              onPressed: () => unawaited(_startOver()),
              child: const Text('Start over…'),
            ),
          ],
        ),
      const Divider(height: HdsSpace.xl),
    ],
  );

  List<Widget> _moved(BuildContext context, RelocationReceiptDto r) => <Widget>[
    const SizedBox(height: HdsSpace.lg),
    Semantics(header: true, child: Text('Move of your data', style: context.text.titleSmall)),
    const SizedBox(height: HdsSpace.sm),
    Text(
      'Moved on ${describeTime(r.finishedAt)} by version ${r.appVersion}: '
      '${formatBytes(r.bytes)} in ${countLabel(r.files, 'file')}, ${countLabel(r.projects.length, 'project')}.',
    ),
    _folder('Old folder', r.from),
    const SizedBox(height: HdsSpace.md),
    MoveReport(receipt: r),
  ];
}
