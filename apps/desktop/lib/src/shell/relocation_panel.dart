import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../app/relocation_controller.dart';
import '../connections/connection_dialogs.dart' show confirmAction;
import '../explorer/workspace_parts.dart' show countLabel;
import '../updates/update_dialog.dart' show formatBytes;

/// Asks before the copy that earlier attempts left is deleted.
Future<bool> confirmStartOver(BuildContext context) => confirmAction(
  context,
  title: 'Delete the unfinished copy?',
  message:
      'What earlier attempts copied is deleted, and the next one begins anew. The old folder and your projects in it are '
      'not touched.',
  confirm: 'Delete the copy',
  destructive: true,
);

/// Shown on the splash when there is data of an earlier version: what would
/// be moved, how far the move is, or why it did not work. Going on with the
/// old folder is possible until the new one takes its place.
class RelocationPanel extends StatelessWidget {
  const RelocationPanel({super.key, required this.controller});

  final RelocationController controller;

  static const double _width = 560;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (BuildContext context, _) => ConstrainedBox(
      key: ValueKey<String>('relocation-${controller.step.name}'),
      constraints: const BoxConstraints(maxWidth: _width),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: switch (controller.step) {
          RelocationStep.idle || RelocationStep.looking => const <Widget>[],
          RelocationStep.offered => _offer(context),
          RelocationStep.blocked => _blocked(context),
          RelocationStep.moving => _moving(context),
          RelocationStep.failed => _failed(context),
          RelocationStep.cancelled => _cancelled(context),
        },
      ),
    ),
  );

  // ---- the states ------------------------------------------------------

  List<Widget> _offer(BuildContext context) {
    final plan = controller.plan!;
    // After several failures in a row the old folder is the first choice.
    final doubtful = !plan.autoStart;
    final again = plan.lastProblem == null ? '' : ' The last attempt did not work: ${asSentence(plan.lastProblem!)}';
    return <Widget>[
      _title(context, 'Move your data to its new folder?'),
      _text(
        context,
        'handuFORGE now keeps its data in a folder with its own name. Your projects, settings, connections and environments are '
        'copied there. Your original files stay where they are.',
      ),
      const SizedBox(height: HdsSpace.lg),
      _facts(context, <(String, String)>[
        ('From', plan.from),
        ('To', plan.to),
        if (plan.projectNames.isNotEmpty) ('Projects to', plan.projectsTo),
        if (plan.projectNames.isNotEmpty) ('Projects', _names(plan.projectNames)),
        if (plan.environments.isNotEmpty) ('Environments', _names(plan.environments)),
        ('Size', '${formatBytes(plan.bytes)} in ${countLabel(plan.files, 'file')}'),
        if (plan.linked.isNotEmpty) ('Stay where they are (links)', _names(plan.linked)),
      ]),
      if (doubtful)
        _note(
          context,
          'relocation-warning',
          'Several attempts in a row did not work.$again You can go on with the old folder; nothing is missing there.',
        )
      else if (again.isNotEmpty)
        _note(context, 'relocation-warning', '${again.trimLeft()} What was copied is used again.'),
      ..._kept(context),
      _buttons(<Widget>[
        if (doubtful) ...<Widget>[_oldFolder(primary: true), _action('relocation-move', 'Move now', controller.move)] else ...<Widget>[
          _action('relocation-move', 'Move now', controller.move, primary: true),
          _oldFolder(),
        ],
        if (again.isNotEmpty) _startOver(context),
      ]),
    ];
  }

  List<Widget> _blocked(BuildContext context) {
    final kind = controller.blockedKind;
    final (title, advice) = switch (kind) {
      'app_open' => ('handuFORGE is open in another window', 'Close it, then choose Try again.'),
      'being_moved' => ('Another window is moving your data', 'This window goes on when it is done.'),
      'runs_in_progress' => ('Background runs are not finished', 'They are not cut short: the move waits for them.'),
      'runtime_wont_stop' => ('The background runtime does not stop', 'Wait a moment, then choose Try again.'),
      'no_space' => ('There is not enough space', 'Make room on this disk, then choose Try again.'),
      'not_writable' => ('The new folder cannot be written to', 'Correct this, then choose Try again.'),
      _ => ('Your data cannot be moved now', 'Try again later.'),
    };
    return <Widget>[
      _title(context, title),
      _reason(context),
      _text(context, '$advice Nothing was changed in the old folder.'),
      if (kind == 'being_moved')
        const Padding(
          padding: EdgeInsets.only(top: HdsSpace.lg),
          child: HdsActivityBar(semanticsLabel: null),
        )
      else
        _buttons(<Widget>[
          if (kind == 'runs_in_progress')
            _action('relocation-move', 'Move when they are finished', controller.move, primary: true)
          else
            _action('relocation-retry', 'Try again', controller.retry, primary: true),
          _oldFolder(),
        ]),
    ];
  }

  List<Widget> _moving(BuildContext context) {
    final p = controller.progress;
    final plan = controller.plan;
    final counted = p != null && p.totalBytes > 0;
    final what = switch (p?.phase) {
      'waiting' => 'Waiting for ${p!.item.isEmpty ? 'background runs' : p.item} to finish',
      'copying' => 'Copying',
      'verifying' => 'Comparing the copy with the original',
      'updating' => 'Updating the copy',
      'switching' => 'Changing to the new folder',
      'finishing' => 'Finishing',
      _ => 'Checking your data',
    };
    final item = p == null || p.phase == 'waiting' ? '' : p.item;
    return <Widget>[
      _title(context, 'Moving your data to its new folder'),
      if (plan != null) _facts(context, <(String, String)>[('From', plan.from), ('To', plan.to)]),
      const SizedBox(height: HdsSpace.lg),
      HdsProgress(
        key: const ValueKey<String>('relocation-progress'),
        value: counted ? p.doneBytes / p.totalBytes : null,
        label: counted ? '${formatBytes(p.doneBytes)} of ${formatBytes(p.totalBytes)}' : null,
      ),
      const SizedBox(height: HdsSpace.md),
      // Read out when the phase changes, not for every file.
      Semantics(liveRegion: true, child: Text(controller.stopping ? 'Stopping…' : what, key: const ValueKey<String>('relocation-phase'))),
      ExcludeSemantics(
        child: Text(item, maxLines: 1, overflow: TextOverflow.ellipsis, style: _muted(context)),
      ),
      const SizedBox(height: HdsSpace.md),
      _text(context, 'Your original files stay where they are.'),
      _buttons(<Widget>[_oldFolder(enabled: controller.canStop && !controller.stopping)]),
    ];
  }

  List<Widget> _failed(BuildContext context) => <Widget>[
    _title(context, 'Your data was not moved'),
    _reason(context),
    _text(
      context,
      'Your data in the old folder was not changed, and you can go on using it there.'
      '${controller.plan == null ? '' : ' Try again uses what was copied so far; Start over deletes that copy first.'}',
    ),
    ..._kept(context),
    _buttons(<Widget>[
      _action('relocation-retry', 'Try again', controller.retry, primary: true),
      if (controller.plan != null) _startOver(context),
      _oldFolder(),
    ]),
  ];

  List<Widget> _cancelled(BuildContext context) => <Widget>[
    _title(context, 'The move was stopped'),
    _text(context, 'Your data is in the old folder, as it was. What was copied so far is used when the move goes on.'),
    _buttons(<Widget>[_action('relocation-retry', 'Go on moving', controller.move, primary: true), _oldFolder()]),
  ];

  // ---- parts -----------------------------------------------------------

  static TextStyle? _muted(BuildContext context) => context.text.bodySmall?.copyWith(color: context.hds.textMuted);

  static String _names(List<String> names, {int most = 3}) =>
      names.length <= most + 1 ? names.join(', ') : '${names.take(most).join(', ')} and ${names.length - most} more';

  Widget _title(BuildContext context, String text) => Padding(
    padding: const EdgeInsets.only(bottom: HdsSpace.md),
    child: Semantics(
      header: true,
      liveRegion: true,
      child: Text(text, style: context.text.titleSmall?.copyWith(fontSize: HdsType.bodyLarge)),
    ),
  );

  Widget _text(BuildContext context, String text) => Text(text, style: _muted(context));

  Widget _reason(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: HdsSpace.md),
    child: SelectableText(asSentence(controller.problem ?? ''), key: const ValueKey<String>('relocation-problem')),
  );

  Widget _facts(BuildContext context, List<(String, String)> rows) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      for (final (label, value) in rows)
        Padding(
          padding: const EdgeInsets.only(bottom: HdsSpace.xs),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              SizedBox(width: 110, child: Text(label, style: _muted(context))),
              Expanded(child: SelectableText(value, style: context.text.bodySmall)),
            ],
          ),
        ),
    ],
  );

  Widget _note(BuildContext context, String key, String text) => Padding(
    key: ValueKey<String>(key),
    padding: const EdgeInsets.only(top: HdsSpace.md),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Icon(Icons.warning_amber, size: HdsSize.iconMd, color: context.hds.warning),
        const SizedBox(width: HdsSpace.md),
        Expanded(child: SelectableText(text, style: context.text.bodySmall)),
      ],
    ),
  );

  List<Widget> _kept(BuildContext context) => <Widget>[
    if (controller.keptCopies.isNotEmpty)
      _note(
        context,
        'relocation-kept',
        'These copies of projects from an earlier attempt stay, because they may have been used since:\n${controller.keptCopies.join('\n')}',
      ),
  ];

  Widget _buttons(List<Widget> buttons) => Padding(
    padding: const EdgeInsets.only(top: HdsSpace.xl),
    child: Wrap(spacing: HdsSpace.md, runSpacing: HdsSpace.md, children: buttons),
  );

  Widget _action(String key, String label, Future<void> Function() run, {bool primary = false}) {
    final onPressed = controller.busy ? null : () => run();
    return primary
        ? FilledButton(key: ValueKey<String>(key), autofocus: true, onPressed: onPressed, child: Text(label))
        : OutlinedButton(key: ValueKey<String>(key), onPressed: onPressed, child: Text(label));
  }

  Widget _startOver(BuildContext context) => _action('relocation-start-over', 'Start over…', () async {
    if (await confirmStartOver(context)) {
      await controller.startOver();
    }
  });

  Widget _oldFolder({bool primary = false, bool enabled = true}) {
    const key = ValueKey<String>('relocation-old-folder');
    const label = Text('Use the old folder for now');
    final onPressed = enabled ? controller.useOldFolder : null;
    return primary
        ? FilledButton(key: key, autofocus: true, onPressed: onPressed, child: label)
        : OutlinedButton(key: key, onPressed: onPressed, child: label);
  }
}
