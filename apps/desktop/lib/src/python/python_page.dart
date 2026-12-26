import 'dart:async';
import 'dart:math' as math;

import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app/app_controller.dart';
import '../app/export_place.dart';
import '../app/scope.dart';
import '../connections/connection_dialogs.dart' show confirmAction;
import '../engine/engine.dart';
import '../explorer/workspace_parts.dart' show countLabel;
import '../updates/update_dialog.dart' show formatBytes;
import 'python_controller.dart';
import 'python_dialogs.dart';

/// Pythons, environments and their packages. It works without a project.
class PythonPage extends StatefulWidget {
  const PythonPage({super.key});

  @override
  State<PythonPage> createState() => _PythonPageState();
}

class _PythonPageState extends State<PythonPage> {
  PythonController? _ctl;

  /// The question whose dialog is open.
  PythonQuestion? _asked;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = AppScope.of(context);
    final ctl = scope.python;
    if (identical(ctl, _ctl)) {
      return;
    }
    _ctl?.removeListener(_ask);
    _ctl = ctl..addListener(_ask);
    final notebooks = scope.notebooks;
    ctl
      ..shown = true
      ..onChanged = (() => unawaited(notebooks.refresh()))
      ..openNotebook = () {
        final path = notebooks.path;
        return path == null ? null : (path: path, environment: notebooks.environment);
      };
    // Other pages and programs change environments too, so it reads again
    // each time it is shown. After the frame: it tells its listeners.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(ctl.refresh());
        _ask();
      }
    });
  }

  @override
  void dispose() {
    _ctl
      ?..removeListener(_ask)
      ..shown = false;
    super.dispose();
  }

  /// Shows what an operation asks. It may have been waiting since another
  /// page was open.
  void _ask() {
    final q = _ctl?.question;
    if (q == null || identical(q, _asked)) {
      return;
    }
    _asked = q;
    WidgetsBinding.instance
      ..addPostFrameCallback((_) => unawaited(_show(q)))
      ..ensureVisualUpdate();
  }

  Future<void> _show(PythonQuestion q) async {
    final ctl = _ctl!;
    if (!mounted || !identical(ctl.question, q)) {
      return;
    }
    final yes = await switch (q) {
      PythonReview() => showDialog<bool>(
        context: context,
        builder: (_) => ReviewDialog(review: q),
      ),
      PythonCopyNeeded(:final text) => confirmAction(
        context,
        title: 'Copy the app\'s Python?',
        message: '$text\n\nThe copy is kept in the app\'s data folder and is used by every environment made from it.',
        confirm: 'Copy and go on',
        destructive: false,
      ),
    };
    await ctl.answer(q, yes: yes ?? false);
  }

  @override
  Widget build(BuildContext context) {
    final ctl = AppScope.of(context).python;
    return ListenableBuilder(
      listenable: ctl,
      builder: (BuildContext context, _) {
        final c = context.hds;
        return Material(
          color: c.canvas,
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints box) => _tall(context, box, ctl, <Widget>[
              WorkspaceHeader(
                title: 'Python',
                subtitle: ctl.busy ?? 'Environments and their packages',
                icon: Icons.memory_outlined,
                actions: <Widget>[
                  ToolbarIconButton(
                    key: const ValueKey<String>('py-refresh'),
                    icon: Icons.refresh,
                    tooltip: 'Refresh',
                    onPressed: ctl.loading || ctl.occupied ? null : ctl.refresh,
                  ),
                  if (ctl.loaded) ...<Widget>[
                    OutlinedButton.icon(
                      key: const ValueKey<String>('py-find'),
                      onPressed: ctl.occupied ? null : ctl.discover,
                      icon: const Icon(Icons.search, size: HdsSize.iconMd),
                      label: const Text('Find Python'),
                    ),
                    FilledButton.icon(
                      key: const ValueKey<String>('py-new'),
                      onPressed: ctl.occupied ? null : () => _new(context, ctl),
                      icon: const Icon(Icons.add, size: HdsSize.iconMd),
                      label: const Text('New environment'),
                    ),
                  ],
                ],
              ),
              SizedBox(height: 2, child: ctl.loading || ctl.busy != null ? const HdsActivityBar() : null),
              Expanded(child: _body(ctl, box.maxWidth)),
            ]),
          ),
        );
      },
    );
  }

  /// The page, which scrolls as a whole where large text leaves no room for
  /// what is below its title. The operation stays in view.
  Widget _tall(BuildContext context, BoxConstraints box, PythonController ctl, List<Widget> page) {
    final scale = MediaQuery.textScalerOf(context).scale(HdsType.body) / HdsType.body;
    final least = scale <= 1 ? 0.0 : (box.maxWidth < 900 ? 440 : 340) * scale;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Expanded(
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints room) => SingleChildScrollView(
              primary: false,
              child: SizedBox(
                height: math.max(room.maxHeight, least),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: page),
              ),
            ),
          ),
        ),
        if (ctl.operation case final o? when !o.dismissed) _OperationStrip(controller: ctl, operation: o, height: box.maxHeight / 3),
      ],
    );
  }

  Widget _body(PythonController ctl, double width) {
    if (!ctl.loaded) {
      return ctl.loadError == null || ctl.loading
          ? const HdsLoadingView(label: 'Looking at the environments…')
          : EmptyState(
              icon: Icons.error_outline,
              title: 'The environments could not be read',
              message: ctl.loadError,
              actions: <Widget>[FilledButton(onPressed: ctl.refresh, child: const Text('Try again'))],
            );
    }
    final detail = _Detail(controller: ctl);
    if (width < 900) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _Picker(controller: ctl),
          Expanded(child: detail),
        ],
      );
    }
    final c = context.hds;
    return ResizableSplit(
      axis: Axis.horizontal,
      initialExtent: 260,
      minFirst: 200,
      minSecond: 480,
      first: DecoratedBox(
        decoration: BoxDecoration(color: c.panel),
        child: _List(controller: ctl),
      ),
      second: detail,
    );
  }
}

Future<void> _new(BuildContext context, PythonController ctl, {PythonProjectEnvDto? project}) => showDialog<void>(
  context: context,
  builder: (_) => NewEnvironmentDialog(controller: ctl, project: project),
);

Future<void> _chooseFile(BuildContext context, PythonController ctl) async {
  final path = await AppScope.of(context).dialogs.openLocation(label: 'Python interpreter');
  if (path != null) {
    await ctl.setInterpreter(path);
  }
}

/// A state of an environment in a word, with its tone.
(String, HdsTone) _state(PythonEnvDto e) => switch (e.state) {
  'ready' => ('Ready', HdsTone.success),
  'no_kernel' => ('No ipykernel', HdsTone.warning),
  'base_missing' => ('Python missing', HdsTone.danger),
  'base_changed' => ('Python updated', HdsTone.warning),
  'interrupted' => ('Unfinished change', HdsTone.danger),
  'changing' => ('Being changed', HdsTone.neutral),
  'too_old' => ('Python too old', HdsTone.danger),
  _ => ('Not usable', HdsTone.danger),
};

// ---- the list --------------------------------------------------------------------

class _Row {
  const _Row(this.selection, this.title, this.subtitle, this.state, this.tone);

  final PythonSelection selection;
  final String title;
  final String subtitle;

  /// Said in the tooltip, because a dot alone says nothing to many people.
  final String state;
  final HdsTone tone;
}

/// The groups of the list with their rows. The empty ones stay out, but not
/// the environments.
List<(String, List<_Row>)> _groups(PythonController ctl) => <(String, List<_Row>)>[
  if (ctl.runtimes.isNotEmpty)
    (
      'Pythons',
      <_Row>[
        for (final r in ctl.runtimes)
          _Row(
            (group: PythonGroup.runtime, id: r.id),
            r.title,
            r.origin == 'none' ? 'Choose one' : r.version ?? 'Version not known',
            r.origin == 'none'
                ? 'Not set up'
                : r.problem != null
                ? 'Not usable'
                : r.current
                ? 'Used for notebooks'
                : 'Can be used',
            r.origin == 'none'
                ? HdsTone.warning
                : r.problem != null
                ? HdsTone.danger
                : r.current
                ? HdsTone.success
                : HdsTone.neutral,
          ),
      ],
    ),
  (
    'Environments',
    <_Row>[
      for (final e in ctl.envs)
        _Row((group: PythonGroup.environment, id: e.name), e.name, 'Python ${e.version ?? e.baseVersion}', _state(e).$1, _state(e).$2),
    ],
  ),
  if (ctl.projectNames.isNotEmpty)
    (
      'This project',
      <_Row>[
        for (final p in ctl.projectNames)
          _Row(
            (group: PythonGroup.project, id: p.name),
            p.name,
            p.exists ? 'Uses ${p.local}' : 'Not on this computer',
            p.problem != null
                ? 'Its description cannot be used'
                : p.exists
                ? 'On this computer'
                : 'Not on this computer',
            p.problem != null
                ? HdsTone.danger
                : p.exists
                ? HdsTone.success
                : HdsTone.warning,
          ),
      ],
    ),
  if (ctl.deleted.isNotEmpty)
    (
      'Deleted',
      <_Row>[
        for (final d in ctl.deleted)
          _Row((group: PythonGroup.deleted, id: d.id), d.name, 'Removed ${describeTime(d.removedAt)}', 'Can be restored', HdsTone.neutral),
      ],
    ),
];

class _List extends StatelessWidget {
  const _List({required this.controller});

  final PythonController controller;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return ListView(
      padding: const EdgeInsets.symmetric(vertical: HdsSpace.md),
      children: <Widget>[
        for (final (title, rows) in _groups(controller)) ...<Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(HdsSpace.lg, HdsSpace.md, HdsSpace.lg, HdsSpace.xs),
            child: HdsSectionLabel(title, count: rows.isEmpty ? null : rows.length),
          ),
          if (rows.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.xs),
              child: Text('None yet', style: context.text.bodySmall?.copyWith(color: c.textMuted)),
            ),
          for (final r in rows)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: HdsSpace.md, vertical: 1),
              child: HdsPressable(
                key: ValueKey<String>('py-row-${r.selection.group.name}-${r.selection.id}'),
                selected: r.selection == controller.selection,
                marker: true,
                tooltip: r.state,
                padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.sm),
                onPressed: () => controller.select(r.selection.group, r.selection.id),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(r.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                          Text(
                            r.subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: context.text.bodySmall?.copyWith(color: c.textMuted),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: HdsSpace.md),
                    HdsDot(color: r.tone.color(c), semanticsLabel: r.state),
                  ],
                ),
              ),
            ),
        ],
      ],
    );
  }
}

/// The list as one field, where there is no room beside the details.
class _Picker extends StatelessWidget {
  const _Picker({required this.controller});

  final PythonController controller;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final groups = _groups(controller).where(((String, List<_Row>) g) => g.$2.isNotEmpty);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.xl, vertical: HdsSpace.md),
      decoration: BoxDecoration(
        color: c.panel,
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      child: Semantics(
        label: 'Shown',
        child: HdsDropdownHeight(
          child: DropdownButtonFormField<PythonSelection>(
            key: const ValueKey<String>('py-picker'),
            initialValue: controller.selection,
            isDense: true,
            isExpanded: true,
            items: <DropdownMenuItem<PythonSelection>>[
              for (final (title, rows) in groups)
                for (final r in rows)
                  DropdownMenuItem<PythonSelection>(
                    value: r.selection,
                    child: Text('$title: ${r.title}, ${r.state}', maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
            ],
            onChanged: (PythonSelection? s) => s == null ? null : controller.select(s.group, s.id),
          ),
        ),
      ),
    );
  }
}

// ---- the details -----------------------------------------------------------------

class _Detail extends StatelessWidget {
  const _Detail({required this.controller});

  final PythonController controller;

  @override
  Widget build(BuildContext context) {
    final ctl = controller;
    if (ctl.selectedEnv case final e?) {
      return _EnvDetail(key: ValueKey<String>('py-env-${e.name}'), controller: ctl, env: e);
    }
    if (ctl.selectedProjectEnv case final p?) {
      return _ProjectDetail(controller: ctl, project: p);
    }
    if (ctl.selectedDeleted case final d?) {
      return _DeletedDetail(controller: ctl, env: d);
    }
    if (ctl.selectedRuntime case final r?) {
      return _RuntimeDetail(controller: ctl, runtime: r);
    }
    return EmptyState(
      icon: Icons.memory_outlined,
      title: 'No Python is set up',
      message: ctl.integrity?.state == 'not_bundled'
          ? 'This build does not include one. Find a Python 3.11 or newer on this computer, or choose its file. You can get one from python.org.'
          : 'Find a Python 3.11 or newer on this computer, or choose its file.',
      actions: <Widget>[
        FilledButton(onPressed: ctl.occupied ? null : ctl.discover, child: const Text('Find Python')),
        OutlinedButton(
          key: const ValueKey<String>('py-choose'),
          onPressed: ctl.occupied ? null : () => _chooseFile(context, ctl),
          child: const Text('Choose a file…'),
        ),
      ],
    );
  }
}

/// The title of the details: a name, its state, a line about it and what can
/// be done.
class _Head extends StatelessWidget {
  const _Head({required this.title, this.badges = const <Widget>[], required this.about, this.actions = const <Widget>[]});

  final String title;
  final List<Widget> badges;
  final String about;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(HdsSpace.xl, HdsSpace.xl, HdsSpace.xl, HdsSpace.lg),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Wrap(
          spacing: HdsSpace.md,
          runSpacing: HdsSpace.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            Semantics(
              header: true,
              child: Text(title, style: context.text.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
            ),
            ...badges,
          ],
        ),
        const SizedBox(height: HdsSpace.xs),
        Text(about, style: context.text.bodySmall?.copyWith(color: context.hds.textMuted)),
        if (actions.isNotEmpty) ...<Widget>[
          const SizedBox(height: HdsSpace.lg),
          Wrap(spacing: HdsSpace.md, runSpacing: HdsSpace.md, crossAxisAlignment: WrapCrossAlignment.center, children: actions),
        ],
      ],
    ),
  );
}

/// Something about the environment that needs attention, with what to do.
class _Banner extends StatelessWidget {
  const _Banner({super.key, required this.text, required this.tone, this.actions = const <Widget>[]});

  final String text;
  final HdsTone tone;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return Container(
      margin: const EdgeInsets.fromLTRB(HdsSpace.xl, 0, HdsSpace.xl, HdsSpace.lg),
      padding: const EdgeInsets.all(HdsSpace.lg),
      decoration: BoxDecoration(
        color: c.panel,
        borderRadius: BorderRadius.circular(HdsRadius.md),
        border: Border.all(color: c.border),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            tone == HdsTone.danger ? Icons.error_outline : Icons.info_outline,
            size: HdsSize.iconMd,
            color: tone == HdsTone.neutral ? c.textMuted : tone.color(c),
          ),
          const SizedBox(width: HdsSpace.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(text),
                if (actions.isNotEmpty) ...<Widget>[
                  const SizedBox(height: HdsSpace.md),
                  Wrap(spacing: HdsSpace.md, runSpacing: HdsSpace.md, children: actions),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

const EdgeInsets _pagePadding = EdgeInsets.fromLTRB(HdsSpace.xl, 0, HdsSpace.xl, HdsSpace.xl);

/// A path with buttons to copy it and to open its folder.
class _Location extends StatelessWidget {
  const _Location({required this.path, required this.folder});

  final String path;
  final String folder;

  @override
  Widget build(BuildContext context) => Row(
    children: <Widget>[
      Expanded(child: SelectableText(path, style: context.mono)),
      ToolbarIconButton(
        icon: Icons.copy,
        tooltip: 'Copy the location',
        onPressed: () => Clipboard.setData(ClipboardData(text: path)),
      ),
      ToolbarIconButton(
        icon: Icons.folder_open,
        tooltip: 'Open the folder',
        onPressed: () async {
          final app = AppScope.of(context).app;
          var opened = false;
          try {
            opened = await launchUrl(Uri.directory(folder));
          } on Object {
            // Said below.
          }
          if (!opened) {
            app.notify('Could not open $folder', isError: true);
          }
        },
      ),
    ],
  );
}

String _parent(String path) {
  final cut = path.lastIndexOf(RegExp(r'[/\\]'));
  return cut <= 0 ? path : path.substring(0, cut);
}

// ---- a Python --------------------------------------------------------------------

class _RuntimeDetail extends StatelessWidget {
  const _RuntimeDetail({required this.controller, required this.runtime});

  final PythonController controller;
  final PythonRuntime runtime;

  @override
  Widget build(BuildContext context) {
    final ctl = controller;
    final r = runtime;
    final py = ctl.python!;
    final free = !ctl.occupied;
    final none = r.origin == 'none';
    return ListView(
      children: <Widget>[
        _Head(
          title: r.version == null ? r.title : 'Python ${r.version}',
          badges: <Widget>[
            if (r.protected) const StatusBadge(label: 'Protected', icon: Icons.lock_outline),
            if (r.current && !none) const StatusBadge(label: 'Used for notebooks', tone: HdsTone.success, dot: true),
          ],
          about: switch (r.origin) {
            'bundled' => 'Came with handuFORGE. Notebooks can use it; packages cannot be added.',
            'copy' => 'A copy of the Python that came with handuFORGE. Notebooks can use it; packages cannot be added.',
            'chosen' => 'You chose it for notebooks. Make an environment to add packages; this Python is not changed.',
            'none' => 'Notebooks and scripts without an environment cannot run. Find a Python, or choose its file.',
            'development' => 'Set by HDS_PYTHON. Make an environment to add packages; this Python is not changed.',
            _ => '${r.title}. Make an environment to add packages; this Python is not changed.',
          },
          actions: <Widget>[
            if (!r.current && r.problem == null)
              OutlinedButton(
                key: const ValueKey<String>('py-use'),
                onPressed: free ? () => ctl.setInterpreter(r.origin == 'bundled' ? null : r.path) : null,
                child: const Text('Use for notebooks'),
              ),
            if (r.origin == 'chosen')
              OutlinedButton(
                key: const ValueKey<String>('py-clear'),
                onPressed: free ? () => ctl.setInterpreter(null) : null,
                child: const Text('Clear choice'),
              ),
            if (r.current)
              OutlinedButton(
                key: const ValueKey<String>('py-choose'),
                onPressed: free ? () => _chooseFile(context, ctl) : null,
                child: Text(none ? 'Choose a file…' : 'Choose another file…'),
              ),
          ],
        ),
        if (r.problem != null && !none) _Banner(text: 'Not usable: ${r.problem}', tone: HdsTone.danger),
        if (!none)
          Padding(
            padding: _pagePadding,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (r.path != null) _Location(path: r.path!, folder: _parent(r.path!)),
                const SizedBox(height: HdsSpace.md),
                KeyValueTable(
                  rows: <(String, String)>[
                    ('ipykernel', r.ipykernel ?? 'not installed'),
                    if (r.current) ...<(String, String)>[
                      ('pyarrow', py.pyarrow ?? 'not installed'),
                      ('pandas', py.pandas ?? 'not installed'),
                    ],
                  ],
                ),
              ],
            ),
          ),
        if (r.protected) _bundled(context, ctl),
        if (r.protected && ctl.copies.isNotEmpty) _copies(context, ctl),
        if (r.current) _kernels(context, ctl, py),
      ],
    );
  }

  Widget _bundled(BuildContext context, PythonController ctl) {
    final i = ctl.integrity;
    if (i == null) {
      return const SizedBox.shrink();
    }
    final text = switch (i.state) {
      'ok' =>
        i.checkedFull ? 'Unchanged since packaging: every file was compared.' : 'Unchanged since packaging, by its most important files.',
      'changed' =>
        '${i.blocksKernels ? 'It was changed, so notebooks do not run on it. Install handuFORGE again.' : 'It was changed since packaging, but notebooks can still run on it.'} '
            '${<String>[if (i.changedTotal > 0) '${countLabel(i.changedTotal, 'file')} changed', if (i.missingTotal > 0) '${countLabel(i.missingTotal, 'file')} missing', if (i.addedTotal > 0) '${countLabel(i.addedTotal, 'file')} added'].join(', ')}.',
      'no_manifest' => 'This build has no list of its files, so it cannot be checked.',
      _ => 'It is a copy; the Python it was made from is not in this build.',
    };
    final names = <String>[...i.changed, ...i.missing, ...i.added];
    return SectionCard(
      title: 'Integrity',
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.xl, vertical: HdsSpace.lg),
      trailing: <Widget>[
        if (i.state == 'ok' || i.state == 'changed')
          OutlinedButton(
            key: const ValueKey<String>('py-check'),
            onPressed: ctl.occupied ? null : ctl.checkBundled,
            child: const Text('Check now'),
          ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(text, key: const ValueKey<String>('py-integrity')),
          if (names.isNotEmpty) ...<Widget>[const SizedBox(height: HdsSpace.md), SelectableText(names.join('\n'), style: context.mono)],
        ],
      ),
    );
  }

  Widget _copies(BuildContext context, PythonController ctl) => SectionCard(
    title: 'Copies for environments',
    description: 'Environments made from an AppImage need a copy of its Python that stays when the app is closed.',
    child: Column(
      children: <Widget>[
        for (final copy in ctl.copies)
          SettingRow(
            title: formatBytes(copy.bytes),
            description: copy.usedBy.isEmpty ? '${copy.path}\nNot used' : '${copy.path}\nUsed by ${copy.usedBy.join(', ')}',
            control: ToolbarIconButton(
              key: ValueKey<String>('py-copy-${copy.id}'),
              icon: Icons.delete_outline,
              tooltip: copy.usedBy.isEmpty ? 'Delete this copy' : 'An environment uses this copy',
              onPressed: ctl.occupied || copy.usedBy.isNotEmpty
                  ? null
                  : () async {
                      final ok = await confirmAction(
                        context,
                        title: 'Delete this copy of Python?',
                        message:
                            'This frees ${formatBytes(copy.bytes)} and cannot be undone. No environment uses it; a new copy is made when '
                            'one is needed.',
                      );
                      if (ok) {
                        await ctl.removeCopy(copy);
                      }
                    },
            ),
          ),
      ],
    ),
  );

  Widget _kernels(BuildContext context, PythonController ctl, PythonStatusDto py) {
    final limits = <String>[
      if (py.memoryLimitMb != null) 'Memory ${py.memoryLimitMb} MiB',
      if (py.cpuLimitSecs != null) 'Processor time ${py.cpuLimitSecs} s',
    ];
    final offline = py.networkBlocked && !py.networkBlockSetting;
    return SectionCard(
      title: 'Kernels',
      description: 'For notebooks and Python scripts in every environment, from the next kernel that starts.',
      child: Column(
        children: <Widget>[
          SettingRow(
            title: 'Limits',
            description:
                '${limits.isEmpty ? 'No limit of memory or processor time' : limits.join(', ')}'
                '${py.limitsEnforced ? '' : '. This operating system does not enforce them yet.'}',
            control: OutlinedButton(
              key: const ValueKey<String>('py-limits'),
              onPressed: ctl.occupied
                  ? null
                  : () async {
                      final v = await showDialog<(int?, int?)>(
                        context: context,
                        builder: (_) => KernelLimitsDialog(python: py),
                      );
                      if (v != null) {
                        await ctl.setLimits(memoryMb: v.$1, cpuSecs: v.$2);
                      }
                    },
              child: const Text('Change…'),
            ),
          ),
          SettingRow(
            title: 'Block network access',
            description: py.networkBlocked && !py.networkBlockAvailable
                ? 'This operating system cannot enforce it yet, so kernels do not start while it is on${offline ? ' or offline mode is' : ''}.'
                : offline
                ? 'Offline mode is on, so kernels are cut off from the network now.'
                : 'Kernels and the programs they start cannot reach the network.',
            control: HdsSwitch(
              key: const ValueKey<String>('py-network'),
              semanticLabel: 'Block network access',
              value: py.networkBlockSetting,
              onChanged: ctl.occupied ? null : ctl.setBlockNetwork,
            ),
            divider: false,
          ),
        ],
      ),
    );
  }
}

// ---- an environment --------------------------------------------------------------

class _EnvDetail extends StatefulWidget {
  const _EnvDetail({super.key, required this.controller, required this.env});

  final PythonController controller;
  final PythonEnvDto env;

  @override
  State<_EnvDetail> createState() => _EnvDetailState();
}

class _EnvDetailState extends State<_EnvDetail> {
  int _tab = 0;
  final TextEditingController _filter = TextEditingController();
  late final TextEditingController _note = TextEditingController(text: _ctl.noteOf(_env))
    ..addListener(() => _ctl.typeNote(_env.name, _note.text));

  PythonController get _ctl => widget.controller;
  PythonEnvDto get _env => widget.env;

  @override
  void didUpdateWidget(_EnvDetail old) {
    super.didUpdateWidget(old);
    // What is being typed stays.
    if (old.env.note != _env.note && _note.text == old.env.note) {
      _note.text = _env.note;
    }
  }

  @override
  void dispose() {
    _filter.dispose();
    _note.dispose();
    super.dispose();
  }

  Future<void> _dialog(Widget dialog) => showDialog<void>(context: context, builder: (_) => dialog);

  Future<void> _remove() async {
    final users = _ctl.usedBy(_env.name);
    final ok = await confirmAction(
      context,
      title: 'Remove "${_env.name}"?',
      message:
          'Moves "${_env.name}" to the deleted environments. You can restore it.'
          '${users.isEmpty ? '' : '\n\nThis project uses it in:\n${users.join('\n')}'}',
      confirm: 'Remove',
      destructive: true,
    );
    if (ok) {
      await _ctl.retire(_env.name);
    }
  }

  Future<void> _export() async {
    final name = _env.name;
    final to = await askExportPlace(context, suggestedName: 'requirements.txt', label: 'Requirements', extensions: const <String>['txt']);
    if (to != null) {
      await _ctl.export(name, to.path, overwrite: to.overwrite);
    }
  }

  Future<void> _saveToProject() async {
    final project = _ctl.app.project?.path;
    if (await _ctl.saveToProject(_env.name, project: project) == false && mounted) {
      final ok = await confirmAction(
        context,
        title: 'Replace the description of "${_env.name}"?',
        message:
            'The project already describes an environment of this name. Its Python version and packages are replaced by those of yours.',
        confirm: 'Replace',
        destructive: true,
      );
      if (ok) {
        await _ctl.saveToProject(_env.name, replace: true, project: project);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final e = _env;
    final (word, tone) = _state(e);
    final free = !_ctl.occupied;
    return CustomScrollView(
      slivers: <Widget>[
        SliverToBoxAdapter(
          child: ListenableBuilder(
            listenable: AppScope.of(context).notebooks,
            builder: (BuildContext context, _) => _Head(
              title: e.name,
              badges: <Widget>[StatusBadge(label: word, tone: tone, dot: true)],
              about:
                  'Python ${e.version ?? e.baseVersion}, ${e.inherit ? 'uses the packages of ${e.baseKind == 'bundled' ? 'the bundled Python' : 'its Python'}' : 'has only its own packages'}',
              actions: <Widget>[
                ?_notebookButton(context, free),
                OutlinedButton(
                  key: const ValueKey<String>('py-env-recreate'),
                  onPressed: free ? () => _dialog(RecreateDialog(controller: _ctl, env: e)) : null,
                  child: const Text('Recreate…'),
                ),
                _menu(context, free),
              ],
            ),
          ),
        ),
        SliverToBoxAdapter(child: _banner(context, free)),
        SliverToBoxAdapter(
          child: HdsViewTabs(
            labels: const <String>['Packages', 'Details', 'Activity'],
            counts: <int?>[_ctl.packages?.length, null, null],
            selected: _tab,
            onChanged: (int i) => setState(() => _tab = i),
          ),
        ),
        ...switch (_tab) {
          0 => _packages(context, free),
          1 => <Widget>[SliverToBoxAdapter(child: _details(context, free))],
          _ => <Widget>[SliverToBoxAdapter(child: _activity(context))],
        },
      ],
    );
  }

  /// Uses the environment in the open notebook, by the name the project has
  /// for it.
  Widget? _notebookButton(BuildContext context, bool free) {
    final notebooks = AppScope.of(context).notebooks;
    final path = notebooks.path;
    final name = _ctl.projectNameOf(_env.name);
    final works = _env.state == 'ready' || _env.state == 'base_changed';
    if (path == null || name == null || !works) {
      return null;
    }
    final file = path.split('/').last;
    if (notebooks.environment == name) {
      return StatusBadge(label: 'Used by $file', tone: HdsTone.success);
    }
    return Tooltip(
      message: 'A running kernel of the notebook is stopped',
      child: OutlinedButton(
        key: const ValueKey<String>('py-env-notebook'),
        onPressed: free && !notebooks.running
            ? () async {
                await notebooks.setEnvironment(name);
                await _ctl.refreshProject();
              }
            : null,
        child: Text('Use in $file'),
      ),
    );
  }

  Widget _menu(BuildContext context, bool free) {
    final project = AppScope.of(context).app.project != null;
    final readable = PythonController.readable(_env);
    PopupMenuItem<VoidCallback> item(String key, String label, VoidCallback run, {bool enabled = true}) =>
        PopupMenuItem<VoidCallback>(key: ValueKey<String>('py-env-$key'), value: run, enabled: enabled, child: Text(label));
    return PopupMenuButton<VoidCallback>(
      key: const ValueKey<String>('py-env-more'),
      tooltip: 'More actions',
      icon: const Icon(Icons.more_horiz, size: HdsSize.iconMd),
      enabled: free,
      onSelected: (VoidCallback run) => run(),
      itemBuilder: (_) => <PopupMenuEntry<VoidCallback>>[
        item(
          'duplicate',
          'Duplicate…',
          () => unawaited(_dialog(DuplicateDialog(controller: _ctl, env: _env))),
          enabled: readable,
        ),
        if (project) item('save', 'Save to project', () => unawaited(_saveToProject()), enabled: readable),
        item('export', 'Export requirements…', () => unawaited(_export()), enabled: readable),
        const PopupMenuDivider(),
        item('remove', 'Remove…', () => unawaited(_remove())),
      ],
    );
  }

  Widget _banner(BuildContext context, bool free) {
    final e = _env;
    final recreate = OutlinedButton(
      onPressed: free ? () => _dialog(RecreateDialog(controller: _ctl, env: e)) : null,
      child: const Text('Recreate…'),
    );
    // The engine says it as part of a sentence.
    final reason = e.problem ?? e.hint ?? '';
    final why = reason.isEmpty ? '' : '${_state(e).$1}: $reason';
    final about = switch (e.state) {
      'interrupted' => _Banner(
        key: const ValueKey<String>('py-interrupted'),
        text: 'The last change did not finish. Until it is repaired or recreated, the environment may not work.',
        tone: HdsTone.danger,
        actions: <Widget>[
          FilledButton(
            key: const ValueKey<String>('py-repair'),
            onPressed: free ? () => _dialog(RepairDialog(controller: _ctl, env: e.name)) : null,
            child: const Text('Repair…'),
          ),
          recreate,
        ],
      ),
      'base_changed' => _Banner(
        text: why,
        tone: HdsTone.warning,
        actions: <Widget>[
          OutlinedButton(
            key: const ValueKey<String>('py-accept'),
            onPressed: free ? () => _ctl.acceptBase(e.name) : null,
            child: const Text('Keep using it'),
          ),
          recreate,
        ],
      ),
      'no_kernel' => _Banner(text: why.isEmpty ? 'Install ipykernel to use it for notebooks' : why, tone: HdsTone.warning),
      'ready' => null,
      'changing' => const _Banner(text: 'It is being changed.', tone: HdsTone.neutral),
      _ => _Banner(text: why.isEmpty ? 'It cannot be used.' : why, tone: HdsTone.danger, actions: <Widget>[recreate]),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        ?about,
        if (e.inUse)
          const _Banner(
            key: ValueKey<String>('py-in-use'),
            text: 'A notebook or pipeline runs in it now. Stop its kernel before you change packages.',
            tone: HdsTone.neutral,
          ),
      ],
    );
  }

  // ---- packages ------------------------------------------------------------------

  List<Widget> _packages(BuildContext context, bool free) {
    final c = context.hds;
    final quiet = context.text.bodySmall?.copyWith(color: c.textMuted);
    Widget message(String text) => SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.all(HdsSpace.xl),
        child: Text(text, style: TextStyle(color: c.textMuted)),
      ),
    );
    if (!PythonController.readable(_env)) {
      return <Widget>[message('Its packages cannot be listed until the environment works again.')];
    }
    final all = _ctl.packages;
    if (all == null) {
      return <Widget>[
        if (_ctl.packagesError case final String why)
          message('The packages could not be listed: $why')
        else
          const SliverToBoxAdapter(
            child: Padding(padding: EdgeInsets.all(HdsSpace.xl), child: HdsSkeletonList()),
          ),
      ];
    }
    final words = _filter.text.trim().toLowerCase();
    final shown = words.isEmpty
        ? all
        : <PythonPackageDto>[
            for (final p in all)
              if (p.name.toLowerCase().contains(words) || p.summary.toLowerCase().contains(words)) p,
          ];
    return <Widget>[
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(HdsSpace.xl, HdsSpace.lg, HdsSpace.xl, HdsSpace.md),
          child: Wrap(
            spacing: HdsSpace.md,
            runSpacing: HdsSpace.md,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              SizedBox(
                width: 260,
                child: TextField(
                  key: const ValueKey<String>('py-filter'),
                  controller: _filter,
                  decoration: const InputDecoration(hintText: 'Filter installed packages'),
                  onChanged: (_) => setState(() {}),
                ),
              ),
              FilledButton(
                key: const ValueKey<String>('py-install-wheels'),
                onPressed: free ? () => _dialog(InstallDialog(controller: _ctl, env: _env.name, fromRequirements: false)) : null,
                child: const Text('Install from wheel files…'),
              ),
              OutlinedButton(
                key: const ValueKey<String>('py-install-requirements'),
                onPressed: free ? () => _dialog(InstallDialog(controller: _ctl, env: _env.name, fromRequirements: true)) : null,
                child: const Text('From a requirements file…'),
              ),
            ],
          ),
        ),
      ),
      if (shown.isEmpty)
        message(words.isEmpty ? 'It has no packages.' : 'No installed package matches "${_filter.text.trim()}".')
      else ...<Widget>[
        SliverToBoxAdapter(
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: HdsSpace.xl),
            padding: const EdgeInsets.symmetric(vertical: HdsSpace.xs),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: c.borderInput)),
            ),
            child: _columns(Text('Name', style: quiet), Text('Version', style: quiet), Text('From', style: quiet), null),
          ),
        ),
        SliverList.builder(itemCount: shown.length, itemBuilder: (BuildContext context, int i) => _package(context, shown[i], free)),
        const SliverToBoxAdapter(child: SizedBox(height: HdsSpace.xl)),
      ],
    ];
  }

  static Widget _columns(Widget name, Widget version, Widget from, Widget? action) => Row(
    children: <Widget>[
      Expanded(flex: 3, child: name),
      const SizedBox(width: HdsSpace.md),
      Expanded(flex: 2, child: version),
      const SizedBox(width: HdsSpace.md),
      Expanded(flex: 3, child: from),
      SizedBox(width: HdsSize.iconButton, child: action),
    ],
  );

  Widget _package(BuildContext context, PythonPackageDto p, bool free) {
    final c = context.hds;
    final pip = p.name.toLowerCase() == 'pip';
    final from = pip
        ? 'part of every environment'
        : !p.local
        ? 'its Python'
        : p.requested
        ? 'added by you'
        : p.requiredBy.isNotEmpty
        ? 'needed by ${p.requiredBy.join(', ')}'
        : 'installed here';
    Widget name = Text(p.name);
    if (p.summary.isNotEmpty) {
      name = Tooltip(message: p.summary, child: name);
    }
    return Container(
      key: ValueKey<String>('py-pkg-${p.name}'),
      margin: const EdgeInsets.symmetric(horizontal: HdsSpace.xl),
      constraints: const BoxConstraints(minHeight: HdsSize.headerHeight),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      child: _columns(
        name,
        Text(p.version, style: context.mono),
        Text(from, style: context.text.bodySmall?.copyWith(color: c.textMuted)),
        // pip makes the changes, and the packages of the Python stay as they are.
        !p.local || pip
            ? null
            : ToolbarIconButton(
                key: ValueKey<String>('py-pkg-remove-${p.name}'),
                icon: Icons.delete_outline,
                tooltip: 'Remove ${p.name}…',
                onPressed: free ? () => _ctl.uninstall(_env.name, <String>[p.name]) : null,
              ),
      ),
    );
  }

  // ---- details and activity ------------------------------------------------------

  Widget _details(BuildContext context, bool free) {
    final e = _env;
    final users = _ctl.usedBy(e.name);
    void save() {
      if (free && _note.text.trim() != e.note) {
        unawaited(_ctl.setNote(e.name, _note.text.trim()));
      }
    }

    return Padding(
      padding: const EdgeInsets.all(HdsSpace.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          ListenableBuilder(
            listenable: _note,
            builder: (BuildContext context, _) => HdsField(
              label: 'Note',
              trailing: OutlinedButton(
                key: const ValueKey<String>('py-note-save'),
                onPressed: free && _note.text.trim() != e.note ? save : null,
                child: const Text('Save note'),
              ),
              child: TextField(key: const ValueKey<String>('py-note'), controller: _note, onSubmitted: (_) => save()),
            ),
          ),
          const SizedBox(height: HdsSpace.xl),
          _Location(path: e.path, folder: e.path),
          const SizedBox(height: HdsSpace.md),
          KeyValueTable(
            selectable: true,
            rows: <(String, String)>[
              ('Made from', '${e.baseKind == 'bundled' ? 'The bundled Python' : 'Python'} ${e.baseVersion}'),
              if (e.basePath.isNotEmpty) ('Its Python', e.basePath),
              ('ipykernel', e.ipykernel ?? 'not installed'),
              ('Packages of its Python', e.inherit ? 'visible' : 'not visible'),
              if (e.createdAt != null) ('Created', describeTime(e.createdAt!)),
              ('Added by you', e.requested.isEmpty ? 'nothing' : e.requested.join(', ')),
              if (AppScope.of(context).app.project != null) ('In this project', users.isEmpty ? 'not used' : users.join('\n')),
            ],
          ),
        ],
      ),
    );
  }

  Widget _activity(BuildContext context) {
    final o = _ctl.operation;
    if (o == null || o.env != _env.name || o.log.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(HdsSpace.xl),
        child: Text('The output of the last change appears here until the app is closed.', style: TextStyle(color: context.hds.textMuted)),
      );
    }
    return Padding(
      padding: const EdgeInsets.all(HdsSpace.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          OutlinedButton(
            key: const ValueKey<String>('py-log-copy'),
            onPressed: () => Clipboard.setData(ClipboardData(text: o.log.join('\n'))),
            child: const Text('Copy'),
          ),
          const SizedBox(height: HdsSpace.md),
          SelectableText(o.log.join('\n'), key: const ValueKey<String>('py-log'), style: context.mono),
        ],
      ),
    );
  }
}

// ---- a name of the project, and a deleted environment ----------------------------

class _ProjectDetail extends StatelessWidget {
  const _ProjectDetail({required this.controller, required this.project});

  final PythonController controller;
  final PythonProjectEnvDto project;

  @override
  Widget build(BuildContext context) {
    final ctl = controller;
    final p = project;
    final free = !ctl.occupied;
    final users = ctl.uses[p.name] ?? const <String>[];
    return ListView(
      children: <Widget>[
        _Head(
          title: p.name,
          badges: <Widget>[
            StatusBadge(
              label: p.exists ? 'On this computer' : 'Not on this computer',
              tone: p.exists ? HdsTone.success : HdsTone.warning,
              dot: true,
            ),
          ],
          about: p.exists
              ? 'Where this project says "${p.name}", it uses the environment "${p.local}".'
              : p.local == p.name
              ? 'This project uses an environment of this name.'
              : 'This project was set to use "${p.local}", which is not there any more.',
          actions: <Widget>[
            if (!p.exists)
              FilledButton(
                key: const ValueKey<String>('py-project-create'),
                onPressed: free && p.problem == null ? () => _new(context, ctl, project: p) : null,
                child: const Text('Create environment…'),
              ),
            if (p.exists)
              OutlinedButton(
                key: const ValueKey<String>('py-project-show'),
                onPressed: () => ctl.selectEnv(p.local),
                child: Text('Show "${p.local}"'),
              ),
            if (ctl.envs.isNotEmpty)
              OutlinedButton(
                key: const ValueKey<String>('py-project-bind'),
                onPressed: free
                    ? () async {
                        final open = ctl.app.project?.path;
                        final local = await showDialog<String>(
                          context: context,
                          builder: (_) => BindDialog(controller: ctl, project: p),
                        );
                        if (local != null) {
                          await ctl.bind(p.name, local == p.name ? null : local, project: open);
                        }
                      }
                    : null,
                child: const Text('Use another…'),
              ),
            if (p.local != p.name)
              OutlinedButton(
                key: const ValueKey<String>('py-project-unbind'),
                onPressed: free ? () => ctl.bind(p.name, null, project: ctl.app.project?.path) : null,
                child: Text('Use the one named "${p.name}"'),
              ),
          ],
        ),
        if (p.problem != null) _Banner(text: 'Its description cannot be used: ${p.problem}', tone: HdsTone.danger),
        Padding(
          padding: _pagePadding,
          child: KeyValueTable(
            rows: <(String, String)>[
              ('Used by', users.isEmpty ? 'nothing in this project' : users.join('\n')),
              if (p.described) ...<(String, String)>[
                ('Python', p.python.isEmpty ? 'any version' : p.python),
                ('Packages of its Python', p.inherit ? 'visible' : 'not visible'),
                (p.locked ? 'Packages, exact versions' : 'Packages', p.requirements.isEmpty ? 'none' : p.requirements.join('\n')),
              ] else
                ('Description', 'none in this project'),
            ],
          ),
        ),
      ],
    );
  }
}

class _DeletedDetail extends StatelessWidget {
  const _DeletedDetail({required this.controller, required this.env});

  final PythonController controller;
  final PythonDeletedEnvDto env;

  @override
  Widget build(BuildContext context) {
    final ctl = controller;
    final free = !ctl.occupied;
    final taken = ctl.env(env.name) != null;
    return ListView(
      children: <Widget>[
        _Head(
          title: env.name,
          badges: const <Widget>[StatusBadge(label: 'Deleted')],
          about: 'Removed ${describeTime(env.removedAt)}. It takes ${formatBytes(env.bytes)}.',
          actions: <Widget>[
            Tooltip(
              message: taken ? 'There is an environment of this name' : '',
              child: FilledButton(
                key: const ValueKey<String>('py-restore'),
                onPressed: free && !taken ? () => ctl.restore(env) : null,
                child: const Text('Restore'),
              ),
            ),
            OutlinedButton(
              key: const ValueKey<String>('py-delete'),
              onPressed: free
                  ? () async {
                      final typed = await showDialog<String>(
                        context: context,
                        builder: (_) => EraseDialog(env: env),
                      );
                      if (typed != null) {
                        await ctl.erase(env, typed);
                      }
                    }
                  : null,
              child: const Text('Delete permanently…'),
            ),
          ],
        ),
        if (taken)
          _Banner(text: 'It can be restored once the environment that is called "${env.name}" now is removed.', tone: HdsTone.neutral),
      ],
    );
  }
}

// ---- the running operation -------------------------------------------------------

/// What an operation does now, with Cancel; or how it ended, when that needs
/// attention.
class _OperationStrip extends StatelessWidget {
  const _OperationStrip({required this.controller, required this.operation, required this.height});

  final PythonController controller;
  final PythonOperation operation;

  /// The most room it takes; the rest scrolls.
  final double height;

  static String _phase(PythonOperation o) {
    if (o.cancelling) {
      return 'Stopping…';
    }
    final what = switch (o.phase) {
      'copying_runtime' => 'Copying Python',
      'creating' => 'Creating the environment',
      'resolving' => 'Working out the packages',
      'downloading' => 'Reading the wheel files',
      'installing' => 'Installing; this cannot be stopped',
      'checking' => 'Checking the result',
      _ => 'Starting',
    };
    final done = o.done;
    final total = o.total;
    return <String>[
      '$what${o.item.isEmpty ? '' : ': ${o.item}'}',
      if (done != null) total == null ? formatBytes(done) : '${formatBytes(done)} of ${formatBytes(total)}',
    ].join(', ');
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final o = operation;
    final quiet = context.text.bodySmall?.copyWith(color: c.textMuted);
    final done = o.done;
    final total = o.total;
    final text = o.failure != null
        ? o.failure!
        : o.ended
        ? o.notes.join('\n')
        : _phase(o);
    return Container(
      key: const ValueKey<String>('py-operation'),
      decoration: BoxDecoration(
        color: c.panel,
        border: Border(top: BorderSide(color: c.border)),
      ),
      constraints: BoxConstraints(maxHeight: height),
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints box) => SingleChildScrollView(
          primary: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (!o.ended)
                done != null && total != null && total > 0
                    ? LinearProgressIndicator(value: (done / total).clamp(0, 1), minHeight: 2)
                    : const HdsActivityBar(semanticsLabel: null),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: HdsSpace.xl, vertical: HdsSpace.md),
                child: Row(
                  children: <Widget>[
                    if (o.ended) ...<Widget>[
                      Icon(
                        o.failure != null ? Icons.error_outline : Icons.warning_amber_rounded,
                        size: HdsSize.iconMd,
                        color: o.failure != null ? c.danger : c.warning,
                      ),
                      const SizedBox(width: HdsSpace.lg),
                    ],
                    Expanded(
                      child: Semantics(
                        liveRegion: true,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              o.failure != null
                                  ? '${o.title} failed'
                                  : o.ended
                                  ? '${o.title}: done, but look at this'
                                  : o.title,
                            ),
                            Text(text, key: const ValueKey<String>('py-operation-text'), style: quiet),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: HdsSpace.lg),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: box.maxWidth / 2),
                      child: Wrap(
                        alignment: WrapAlignment.end,
                        spacing: HdsSpace.md,
                        runSpacing: HdsSpace.xs,
                        children: <Widget>[
                          if (!o.ended)
                            OutlinedButton(
                              key: const ValueKey<String>('py-cancel'),
                              onPressed: o.canCancel ? controller.cancel : null,
                              child: const Text('Cancel'),
                            )
                          else ...<Widget>[
                            if (o.log.isNotEmpty)
                              OutlinedButton(
                                key: const ValueKey<String>('py-output'),
                                onPressed: () => showDialog<void>(
                                  context: context,
                                  builder: (_) => OutputDialog(operation: o),
                                ),
                                child: const Text('Show output'),
                              ),
                            TextButton(
                              key: const ValueKey<String>('py-dismiss'),
                              onPressed: controller.dismiss,
                              child: const Text('Dismiss'),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
