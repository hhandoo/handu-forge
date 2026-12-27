import 'package:design_system/design_system.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/scope.dart';
import '../engine/engine.dart';
import '../explorer/workspace_parts.dart' show countLabel;
import '../updates/update_dialog.dart' show formatBytes;
import 'python_controller.dart';

/// Why [name] cannot be the name of a new environment beside [existing];
/// null when it can.
String? environmentNameProblem(String name, Iterable<String> existing) {
  if (name.isEmpty) {
    return 'Enter a name';
  }
  if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$').hasMatch(name)) {
    return 'Use up to 64 letters, digits, "-", "_" or "."; the first is a letter or digit';
  }
  if (name.endsWith('.') || RegExp(r'^(con|prn|aux|nul|com\d|lpt\d)(\.|$)', caseSensitive: false).hasMatch(name)) {
    return 'Windows cannot use this name for a folder';
  }
  if (existing.any((String e) => e.toLowerCase() == name.toLowerCase())) {
    return 'There is an environment of this name';
  }
  return null;
}

Widget _quiet(BuildContext context, String text) => Text(text, style: context.text.bodySmall?.copyWith(color: context.hds.textMuted));

const Widget _gap = SizedBox(height: HdsSpace.lg);

/// A check box with a label and a line of help.
class _Check extends StatelessWidget {
  const _Check({super.key, required this.label, required this.help, required this.value, required this.onChanged});

  final String label;
  final String help;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) => CheckboxListTile(
    contentPadding: EdgeInsets.zero,
    controlAffinity: ListTileControlAffinity.leading,
    title: Text(label),
    subtitle: _quiet(context, help),
    value: value,
    onChanged: (bool? v) => onChanged(v ?? false),
  );
}

/// Files or folders a person chose, each with a button to take it out.
class _Paths extends StatelessWidget {
  const _Paths({
    required this.name,
    required this.label,
    required this.help,
    required this.add,
    required this.paths,
    required this.onAdd,
    required this.onRemove,
  });

  /// Names the keys of its parts.
  final String name;
  final String label;
  final String help;
  final String add;
  final List<String> paths;
  final VoidCallback? onAdd;
  final ValueChanged<String> onRemove;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text(label, style: context.text.labelMedium),
        const SizedBox(height: HdsSpace.xxs),
        _quiet(context, help),
        const SizedBox(height: HdsSpace.sm),
        for (final p in paths)
          Container(
            constraints: const BoxConstraints(minHeight: HdsSize.controlHeight),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: c.border)),
            ),
            child: Row(
              children: <Widget>[
                Expanded(child: Text(p, style: context.mono)),
                ToolbarIconButton(icon: Icons.close, tooltip: 'Take out', onPressed: () => onRemove(p)),
              ],
            ),
          ),
        if (paths.isNotEmpty) const SizedBox(height: HdsSpace.sm),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: OutlinedButton(key: ValueKey<String>('py-add-$name'), onPressed: onAdd, child: Text(add)),
        ),
      ],
    );
  }
}

/// What the dialogs share that ask for folders with wheel files.
mixin _WheelFolders<T extends StatefulWidget> on State<T> {
  final List<String> folders = <String>[];

  Future<void> _addFolder() async {
    final p = await AppScope.of(context).dialogs.folder(confirm: 'Use this folder');
    if (p != null && mounted && !folders.contains(p)) {
      setState(() => folders.add(p));
    }
  }

  Widget foldersField({String help = 'Packages are installed from the wheel files in these folders. Nothing is downloaded.'}) => _Paths(
    name: 'folder',
    label: 'Folders with wheel files',
    help: help,
    add: 'Add folder…',
    paths: folders,
    onAdd: _addFolder,
    onRemove: (String p) => setState(() => folders.remove(p)),
  );
}

/// The Pythons an environment can be made from.
mixin _BaseChoice<T extends StatefulWidget> on State<T> {
  /// None: the one notebooks use.
  String? base;

  /// One that is offered beside those of the page, and what it is called.
  (String, String)? _extra;

  /// Starts with the Python [env] was made from, unless that is of no use
  /// any more.
  void startWith(PythonController ctl, PythonEnvDto env) {
    final path = env.basePath;
    final current = ctl.runtimes.where((PythonRuntime r) => r.current && r.path != null).firstOrNull;
    final same = current != null && (env.baseKind == 'bundled' ? current.protected : current.path == path);
    if (same || path.isEmpty || env.state == 'base_missing' || env.state == 'too_old') {
      return;
    }
    base = path;
    _extra = (path, 'Python ${env.baseVersion}, $path');
  }

  /// Why no environment can be made from what is chosen.
  String? baseProblem(PythonController ctl) =>
      base == null && !ctl.runtimes.any((PythonRuntime r) => r.current && r.path != null) ? 'Choose a Python' : null;

  Future<void> _pick() async {
    final p = await AppScope.of(context).dialogs.openLocation(label: 'Python interpreter');
    if (p != null && mounted) {
      setState(() {
        base = p;
        _extra = (p, p);
      });
    }
  }

  Widget baseField(PythonController ctl) {
    final runtimes = ctl.runtimes;
    final current = runtimes.where((PythonRuntime r) => r.current && r.path != null).firstOrNull;
    final choices = <(String?, String)>[
      if (current != null) (null, 'Python ${current.version ?? '?'}, used for notebooks'),
      for (final r in runtimes)
        if (!r.current && r.path != null && r.version != null && r.problem == null) (r.path, 'Python ${r.version}, ${r.path}'),
    ];
    if (_extra case final extra? when !choices.any(((String?, String) c) => c.$1 == extra.$1)) {
      choices.add(extra);
    }
    return HdsField(
      label: 'Python',
      helper: ctl.candidates == null ? '"Find Python" on the page looks for others on this computer.' : null,
      trailing: OutlinedButton(key: const ValueKey<String>('py-pick-base'), onPressed: _pick, child: const Text('Choose a file…')),
      child: DropdownButtonFormField<String?>(
        key: const ValueKey<String>('py-base'),
        initialValue: base,
        isDense: true,
        isExpanded: true,
        items: <DropdownMenuItem<String?>>[
          for (final (path, label) in choices)
            DropdownMenuItem<String?>(
              value: path,
              child: Text(label, overflow: TextOverflow.ellipsis),
            ),
        ],
        onChanged: (String? v) => setState(() => base = v),
      ),
    );
  }
}

// ---- making environments --------------------------------------------------------

/// Asks for a new environment; [project] is what the open project says about
/// one that is missing here. It starts by itself.
class NewEnvironmentDialog extends StatefulWidget {
  const NewEnvironmentDialog({super.key, required this.controller, this.project});

  final PythonController controller;
  final PythonProjectEnvDto? project;

  @override
  State<NewEnvironmentDialog> createState() => _NewEnvironmentDialogState();
}

class _NewEnvironmentDialogState extends State<NewEnvironmentDialog>
    with _WheelFolders<NewEnvironmentDialog>, _BaseChoice<NewEnvironmentDialog> {
  late final TextEditingController _name = TextEditingController(text: widget.project?.name ?? '');
  final TextEditingController _note = TextEditingController();
  late bool _inherit = widget.project == null || !widget.project!.described || widget.project!.inherit;

  @override
  void dispose() {
    _name.dispose();
    _note.dispose();
    super.dispose();
  }

  /// The project that is open now: [NewEnvironmentDialog.project] is about it.
  String? _open;

  String? get _nameProblem => environmentNameProblem(_name.text.trim(), widget.controller.envs.map((PythonEnvDto e) => e.name));

  String? get _problem => _nameProblem ?? baseProblem(widget.controller);

  @override
  void initState() {
    super.initState();
    _open = widget.controller.app.project?.path;
  }

  void _create() {
    if (_problem != null) {
      return;
    }
    final project = widget.project;
    final spec = PythonNewEnvDto(
      name: _name.text.trim(),
      base: base,
      inherit: _inherit,
      note: _note.text.trim(),
      copyRuntime: false,
      projectName: project?.name,
    );
    Navigator.pop(context);
    widget.controller.create(spec, project: _open, requirements: project?.requirements ?? const <String>[], findLinks: folders).ignore();
  }

  @override
  Widget build(BuildContext context) {
    final project = widget.project;
    final problem = _problem;
    return HdsDialog(
      title: project == null ? 'New environment' : 'Create "${project.name}" for this project',
      width: HdsSize.dialogLg,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          HdsField(
            label: 'Name',
            required: true,
            error: _name.text.isEmpty ? null : _nameProblem,
            child: TextField(
              key: const ValueKey<String>('py-new-name'),
              controller: _name,
              autofocus: true,
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _create(),
            ),
          ),
          _gap,
          baseField(widget.controller),
          if (project != null && project.python.isNotEmpty) ...<Widget>[
            const SizedBox(height: HdsSpace.xs),
            _quiet(context, 'The project asks for Python ${project.python}'),
          ],
          _gap,
          _Check(
            key: const ValueKey<String>('py-new-inherit'),
            label: 'Use the packages of that Python',
            help: _inherit
                ? 'It sees ipykernel and what else is installed there, and that Python is not changed.'
                : 'It starts empty. Notebooks can use it once ipykernel is installed in it from wheel files.',
            value: _inherit,
            onChanged: (bool v) => setState(() => _inherit = v),
          ),
          _gap,
          HdsField(
            label: 'Note',
            child: TextField(key: const ValueKey<String>('py-new-note'), controller: _note, onSubmitted: (_) => _create()),
          ),
          if (project != null && project.requirements.isNotEmpty) ...<Widget>[
            _gap,
            Text('${countLabel(project.requirements.length, 'package')} from the project', style: context.text.labelMedium),
            const SizedBox(height: HdsSpace.xs),
            Text(project.requirements.join('\n'), style: context.mono),
            _gap,
            foldersField(
              help:
                  'The packages are installed from the wheel files in these folders, after you have seen the changes. Nothing is '
                  'downloaded. Without a folder, the environment is made without them.',
            ),
          ],
        ],
      ),
      actions: <Widget>[
        OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        Tooltip(
          message: problem ?? '',
          child: FilledButton(
            key: const ValueKey<String>('py-new-create'),
            onPressed: problem == null ? _create : null,
            child: const Text('Create environment'),
          ),
        ),
      ],
    );
  }
}

/// Asks how to make an environment anew.
class RecreateDialog extends StatefulWidget {
  const RecreateDialog({super.key, required this.controller, required this.env});

  final PythonController controller;
  final PythonEnvDto env;

  @override
  State<RecreateDialog> createState() => _RecreateDialogState();
}

class _RecreateDialogState extends State<RecreateDialog> with _WheelFolders<RecreateDialog>, _BaseChoice<RecreateDialog> {
  late bool _inherit = widget.env.inherit;
  bool _same = true;

  @override
  void initState() {
    super.initState();
    startWith(widget.controller, widget.env);
  }

  void _recreate() {
    Navigator.pop(context);
    widget.controller.recreate(widget.env.name, base: base, inherit: _inherit, sameVersions: _same, findLinks: folders).ignore();
  }

  @override
  Widget build(BuildContext context) => HdsDialog(
    title: 'Recreate "${widget.env.name}"',
    width: HdsSize.dialogLg,
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const Text('A new environment takes its place. The old one goes to the deleted environments, from which it can be restored.'),
        _gap,
        baseField(widget.controller),
        _gap,
        _Check(
          key: const ValueKey<String>('py-recreate-inherit'),
          label: 'Use the packages of that Python',
          help: 'It sees ipykernel and what else is installed there.',
          value: _inherit,
          onChanged: (bool v) => setState(() => _inherit = v),
        ),
        _gap,
        _Check(
          key: const ValueKey<String>('py-recreate-same'),
          label: 'Same versions of its packages',
          help: _same
              ? 'Every package it has is installed in the version it has.'
              : 'What you asked for is installed in the newest version found, with what that needs.',
          value: _same,
          onChanged: (bool v) => setState(() => _same = v),
        ),
        _gap,
        foldersField(),
      ],
    ),
    actions: <Widget>[
      OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      Tooltip(
        message: baseProblem(widget.controller) ?? '',
        child: FilledButton(
          key: const ValueKey<String>('py-recreate'),
          onPressed: baseProblem(widget.controller) == null ? _recreate : null,
          child: const Text('Recreate environment'),
        ),
      ),
    ],
  );
}

/// Asks for the name of a copy of an environment.
class DuplicateDialog extends StatefulWidget {
  const DuplicateDialog({super.key, required this.controller, required this.env});

  final PythonController controller;
  final PythonEnvDto env;

  @override
  State<DuplicateDialog> createState() => _DuplicateDialogState();
}

class _DuplicateDialogState extends State<DuplicateDialog> with _WheelFolders<DuplicateDialog> {
  late final TextEditingController _name = TextEditingController(text: _free());

  String _free() {
    final names = widget.controller.envs.map((PythonEnvDto e) => e.name);
    for (var i = 2; ; i++) {
      final name = '${widget.env.name}-$i';
      if (environmentNameProblem(name, names) == null || name.length > 64) {
        return name;
      }
    }
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  String? get _problem => environmentNameProblem(_name.text.trim(), widget.controller.envs.map((PythonEnvDto e) => e.name));

  void _copy() {
    if (_problem == null) {
      Navigator.pop(context);
      widget.controller.duplicate(widget.env.name, _name.text.trim(), findLinks: folders).ignore();
    }
  }

  @override
  Widget build(BuildContext context) => HdsDialog(
    title: 'Duplicate "${widget.env.name}"',
    width: HdsSize.dialogLg,
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const Text('The copy has the same Python and the same versions of its packages.'),
        _gap,
        HdsField(
          label: 'Name of the copy',
          required: true,
          error: _problem,
          child: TextField(
            key: const ValueKey<String>('py-duplicate-name'),
            controller: _name,
            autofocus: true,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _copy(),
          ),
        ),
        _gap,
        foldersField(),
      ],
    ),
    actions: <Widget>[
      OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(key: const ValueKey<String>('py-duplicate'), onPressed: _problem == null ? _copy : null, child: const Text('Duplicate')),
    ],
  );
}

// ---- changing packages ----------------------------------------------------------

/// Asks for wheel files, or for a requirements file, to install.
class InstallDialog extends StatefulWidget {
  const InstallDialog({super.key, required this.controller, required this.env, required this.fromRequirements});

  final PythonController controller;
  final String env;
  final bool fromRequirements;

  @override
  State<InstallDialog> createState() => _InstallDialogState();
}

class _InstallDialogState extends State<InstallDialog> with _WheelFolders<InstallDialog> {
  final List<String> _files = <String>[];
  bool _upgrade = false;

  Future<void> _addFile() async {
    if (widget.fromRequirements) {
      final p = await AppScope.of(context).dialogs.openLocation(label: 'Requirements file', extensions: const <String>['txt']);
      if (p != null && mounted) {
        setState(
          () => _files
            ..clear()
            ..add(p),
        );
      }
      return;
    }
    final found = await widget.controller.pickWheels();
    if (mounted) {
      setState(() => _files.addAll(found.where((String p) => !_files.contains(p)).toList()));
    }
  }

  void _review() {
    Navigator.pop(context);
    widget.controller
        .install(
          widget.env,
          wheels: widget.fromRequirements ? const <String>[] : _files,
          requirementsFile: widget.fromRequirements ? _files.single : null,
          findLinks: folders,
          upgrade: _upgrade,
        )
        .ignore();
  }

  @override
  Widget build(BuildContext context) {
    final why = _files.isNotEmpty ? null : (widget.fromRequirements ? 'Choose a requirements file' : 'Add a wheel file');
    return HdsDialog(
      title: widget.fromRequirements ? 'Install from a requirements file' : 'Install from wheel files',
      width: HdsSize.dialogLg,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (widget.fromRequirements)
            _Paths(
              name: 'file',
              label: 'Requirements file',
              help: 'One package a line, with or without a version.',
              add: 'Choose file…',
              paths: _files,
              onAdd: _addFile,
              onRemove: (_) => setState(_files.clear),
            )
          else
            _Paths(
              name: 'file',
              label: 'Wheel files',
              help: 'Packages as .whl files.',
              add: 'Add wheel files…',
              paths: _files,
              onAdd: _addFile,
              onRemove: (String p) => setState(() => _files.remove(p)),
            ),
          _gap,
          foldersField(
            help: widget.fromRequirements
                ? 'The packages and what they need are taken from the wheel files in these folders. Nothing is downloaded.'
                : 'What the packages need is also looked for in these folders. The folders of the files above are searched anyway. Nothing is '
                      'downloaded.',
          ),
          _gap,
          _Check(
            key: const ValueKey<String>('py-install-upgrade'),
            label: 'Replace older versions',
            help: 'Otherwise a version that is installed and fits stays.',
            value: _upgrade,
            onChanged: (bool v) => setState(() => _upgrade = v),
          ),
        ],
      ),
      actions: <Widget>[
        OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        Tooltip(
          message: why ?? '',
          child: FilledButton(
            key: const ValueKey<String>('py-install-review'),
            onPressed: why == null ? _review : null,
            child: const Text('Review changes'),
          ),
        ),
      ],
    );
  }
}

/// Asks for the wheel files a repair may need.
class RepairDialog extends StatefulWidget {
  const RepairDialog({super.key, required this.controller, required this.env});

  final PythonController controller;
  final String env;

  @override
  State<RepairDialog> createState() => _RepairDialogState();
}

class _RepairDialogState extends State<RepairDialog> with _WheelFolders<RepairDialog> {
  void _review() {
    Navigator.pop(context);
    widget.controller.repair(widget.env, findLinks: folders).ignore();
  }

  @override
  Widget build(BuildContext context) => HdsDialog(
    title: 'Repair "${widget.env}"',
    width: HdsSize.dialogLg,
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const Text(
          'The environment goes back to what it had before the change that did not finish. You see what is installed, removed and '
          'deleted before anything happens.',
        ),
        _gap,
        foldersField(help: 'Only needed when the change had already replaced or removed packages. Nothing is downloaded.'),
      ],
    ),
    actions: <Widget>[
      OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(key: const ValueKey<String>('py-repair-review'), onPressed: _review, child: const Text('Review changes')),
    ],
  );
}

/// Shows planned changes. Returns true when they are to be made.
class ReviewDialog extends StatelessWidget {
  const ReviewDialog({super.key, required this.review});

  final PythonReview review;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final plan = review.plan;
    List<PythonPlanItemDto> of(String action) => <PythonPlanItemDto>[
      for (final i in plan.items)
        if (i.action == action) i,
    ];
    final added = of('add');
    final changed = of('change');
    final removed = of('remove');
    final installs = added.length + changed.length;
    final sizes = <int?>[for (final i in added.followedBy(changed)) i.size];
    final onlyRemoves = installs == 0 && removed.isNotEmpty;
    final warnings = <String>[
      ...plan.warnings,
      for (final i in plan.items) ...<String>[
        if (i.yanked) '${i.name} ${i.to ?? ''} was withdrawn by its makers',
        if (i.hidesBase) 'This environment uses its own ${i.name} instead of the one of its Python, which stays as it is',
      ],
    ];
    Widget group(String title, List<PythonPlanItemDto> items) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        HdsSectionLabel(title, count: items.length),
        const SizedBox(height: HdsSpace.xs),
        for (final i in items) _item(context, i),
        _gap,
      ],
    );
    return HdsDialog(
      title: review.repair ? 'Repair "${plan.env}"?' : 'Change the packages of "${plan.env}"?',
      width: HdsSize.dialogLg,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (plan.items.isEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: HdsSpace.lg),
              child: Text(
                warnings.isEmpty
                    ? 'All packages are as they were before the change. The environment can be used again.'
                    : 'No package is installed or removed.',
              ),
            ),
          if (added.isNotEmpty) group('Added', added),
          if (changed.isNotEmpty) group('Changed', changed),
          if (removed.isNotEmpty) group('Removed', removed),
          if (installs > 0)
            _quiet(
              context,
              sizes.contains(null)
                  ? 'From wheel files on this computer; the size is not known'
                  : 'From wheel files on this computer, ${formatBytes(sizes.fold(0, (int sum, int? s) => sum + s!))}',
            ),
          for (final w in warnings)
            Padding(
              padding: const EdgeInsets.only(top: HdsSpace.md),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Icon(Icons.warning_amber_rounded, size: HdsSize.iconMd, color: c.warning, semanticLabel: 'Warning'),
                  const SizedBox(width: HdsSpace.md),
                  Expanded(child: SelectableText(w)),
                ],
              ),
            ),
        ],
      ),
      actions: <Widget>[
        OutlinedButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
        FilledButton(
          key: const ValueKey<String>('py-apply'),
          style: onlyRemoves || (review.repair && plan.warnings.isNotEmpty) ? HdsButtons.destructive(context) : null,
          onPressed: () => Navigator.pop(context, true),
          child: Text(
            review.repair
                ? 'Repair environment'
                : onlyRemoves
                ? 'Remove ${countLabel(removed.length, 'package')}'
                : 'Install ${countLabel(installs, 'package')}',
          ),
        ),
      ],
    );
  }

  Widget _item(BuildContext context, PythonPlanItemDto i) => Container(
    key: ValueKey<String>('py-plan-${i.name}'),
    constraints: const BoxConstraints(minHeight: HdsSize.rowHeight),
    decoration: BoxDecoration(
      border: Border(bottom: BorderSide(color: context.hds.border)),
    ),
    child: Row(
      children: <Widget>[
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[Text(i.name), if (!i.requested && i.action == 'add') _quiet(context, 'needed by another package')],
          ),
        ),
        const SizedBox(width: HdsSpace.md),
        Flexible(
          child: Text(switch (i.action) {
            'add' => i.to ?? '',
            'remove' => i.from ?? '',
            _ => '${i.from ?? '?'} to ${i.to ?? '?'}',
          }, style: context.mono),
        ),
      ],
    ),
  );
}

// ---- other questions ------------------------------------------------------------

/// Asks for the environment's name before it is deleted for good. Returns
/// what was typed.
class EraseDialog extends StatefulWidget {
  const EraseDialog({super.key, required this.env});

  final PythonDeletedEnvDto env;

  @override
  State<EraseDialog> createState() => _EraseDialogState();
}

class _EraseDialogState extends State<EraseDialog> {
  final TextEditingController _name = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  bool get _ok => _name.text == widget.env.name;

  void _erase() {
    if (_ok) {
      Navigator.pop(context, _name.text);
    }
  }

  @override
  Widget build(BuildContext context) => HdsDialog(
    title: 'Delete "${widget.env.name}" permanently?',
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text('This frees ${formatBytes(widget.env.bytes)} and cannot be undone.'),
        _gap,
        HdsField(
          label: 'Type the name of the environment',
          helper: widget.env.name,
          child: TextField(
            key: const ValueKey<String>('py-erase-name'),
            controller: _name,
            autofocus: true,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _erase(),
          ),
        ),
      ],
    ),
    actions: <Widget>[
      OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(
        key: const ValueKey<String>('py-erase'),
        style: HdsButtons.destructive(context),
        onPressed: _ok ? _erase : null,
        child: const Text('Delete permanently'),
      ),
    ],
  );
}

/// Asks which environment the open project uses for a name. Returns the name
/// of the environment.
class BindDialog extends StatefulWidget {
  const BindDialog({super.key, required this.controller, required this.project});

  final PythonController controller;
  final PythonProjectEnvDto project;

  @override
  State<BindDialog> createState() => _BindDialogState();
}

class _BindDialogState extends State<BindDialog> {
  late String? _local = widget.project.exists ? widget.project.local : null;

  @override
  Widget build(BuildContext context) => HdsDialog(
    title: 'Environment for "${widget.project.name}"',
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text(
          'Where this project says "${widget.project.name}", its notebooks and pipelines use the environment you choose, on this '
          'computer only. The project is not changed.',
        ),
        _gap,
        HdsField(
          label: 'Environment',
          child: DropdownButtonFormField<String>(
            key: const ValueKey<String>('py-bind-env'),
            initialValue: _local,
            isDense: true,
            isExpanded: true,
            items: <DropdownMenuItem<String>>[
              for (final e in widget.controller.envs)
                DropdownMenuItem<String>(
                  value: e.name,
                  child: Text('${e.name}, Python ${e.version ?? e.baseVersion}', overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (String? v) => setState(() => _local = v),
          ),
        ),
      ],
    ),
    actions: <Widget>[
      OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(
        key: const ValueKey<String>('py-bind'),
        onPressed: _local == null ? null : () => Navigator.pop(context, _local),
        child: const Text('Use this environment'),
      ),
    ],
  );
}

/// Asks for the limits of kernels. Returns memory in MiB and processor time
/// in seconds; null is no limit.
class KernelLimitsDialog extends StatefulWidget {
  const KernelLimitsDialog({super.key, required this.python});

  final PythonStatusDto python;

  @override
  State<KernelLimitsDialog> createState() => _KernelLimitsDialogState();
}

class _KernelLimitsDialogState extends State<KernelLimitsDialog> {
  late final TextEditingController _memory = TextEditingController(text: widget.python.memoryLimitMb?.toString() ?? '');
  late final TextEditingController _cpu = TextEditingController(text: widget.python.cpuLimitSecs?.toString() ?? '');

  @override
  void dispose() {
    _memory.dispose();
    _cpu.dispose();
    super.dispose();
  }

  static String? _wrong(TextEditingController field, int least) {
    final text = field.text.trim();
    final n = int.tryParse(text);
    return text.isEmpty || (n != null && n >= least) ? null : 'Enter a whole number, at least $least';
  }

  bool get _ok => _wrong(_memory, 512) == null && _wrong(_cpu, 10) == null;

  void _save() {
    if (_ok) {
      Navigator.pop(context, (int.tryParse(_memory.text.trim()), int.tryParse(_cpu.text.trim())));
    }
  }

  @override
  Widget build(BuildContext context) => HdsDialog(
    title: 'Kernel limits',
    width: HdsSize.dialogLg,
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text(
          'The operating system holds a kernel to these limits: memory beyond the limit cannot be allocated, and a kernel that has '
          'used up its processor time is stopped. They apply to notebooks and to Notebook and Python script activities, for kernels '
          'started from now on. Leave a field empty for no limit.'
          '${widget.python.limitsEnforced ? '' : ' This operating system does not enforce them yet.'}',
        ),
        _gap,
        HdsField(
          label: 'Memory (MiB)',
          helper: 'At least 512',
          error: _wrong(_memory, 512),
          child: TextField(
            key: const ValueKey<String>('py-limit-memory'),
            controller: _memory,
            autofocus: true,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _save(),
          ),
        ),
        _gap,
        HdsField(
          label: 'Processor time (seconds)',
          helper: 'At least 10',
          error: _wrong(_cpu, 10),
          child: TextField(
            key: const ValueKey<String>('py-limit-cpu'),
            controller: _cpu,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _save(),
          ),
        ),
      ],
    ),
    actions: <Widget>[
      OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(key: const ValueKey<String>('py-limit-save'), onPressed: _ok ? _save : null, child: const Text('Save')),
    ],
  );
}

/// The output of an operation, to read and copy.
class OutputDialog extends StatelessWidget {
  const OutputDialog({super.key, required this.operation});

  final PythonOperation operation;

  @override
  Widget build(BuildContext context) => HdsDialog(
    title: 'Output',
    width: HdsSize.dialogLg,
    content: SelectableText(operation.log.join('\n'), style: context.mono),
    actions: <Widget>[
      OutlinedButton(
        onPressed: () => Clipboard.setData(ClipboardData(text: operation.log.join('\n'))),
        child: const Text('Copy'),
      ),
      FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
    ],
  );
}
