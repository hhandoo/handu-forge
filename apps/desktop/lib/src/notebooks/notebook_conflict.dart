import 'dart:async';

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import 'notebook_controller.dart';

/// Controllers whose question is on screen: it is never asked twice at once.
final Expando<bool> _open = Expando<bool>();

/// Asks what happens when something else changed the open notebook's file.
/// Closing it changes nothing: the question stays in the notebook's banner.
Future<void> showNotebookConflict(BuildContext context, NotebookController ctl) async {
  if (_open[ctl] ?? false) {
    return;
  }
  _open[ctl] = true;
  try {
    await showDialog<void>(
      context: context,
      builder: (_) => _ConflictDialog(controller: ctl),
    );
  } finally {
    _open[ctl] = null;
  }
  if (ctl.conflict) {
    // Not decided: whatever wanted to leave the notebook does not wait on.
    ctl.stay();
  }
}

class _ConflictDialog extends StatefulWidget {
  const _ConflictDialog({required this.controller});

  final NotebookController controller;

  @override
  State<_ConflictDialog> createState() => _ConflictDialogState();
}

class _ConflictDialogState extends State<_ConflictDialog> {
  bool _closed = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onChange);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onChange);
    super.dispose();
  }

  void _onChange() {
    if (!mounted || _closed) {
      return;
    }
    if (widget.controller.conflict) {
      setState(() {});
      return;
    }
    // Settled elsewhere: there is nothing left to ask.
    _closed = true;
    final route = ModalRoute.of(context);
    if (route != null && route.isActive) {
      route.isCurrent ? Navigator.pop(context) : Navigator.removeRoute(context, route);
    }
  }

  /// The dialog closes by itself once [action] settled the conflict, and
  /// stays when it did not.
  VoidCallback? _choice(Future<void> Function() action) => widget.controller.canResolve ? () => unawaited(action()) : null;

  @override
  Widget build(BuildContext context) {
    final ctl = widget.controller;
    final c = context.hds;
    final name = (ctl.path ?? '').split('/').last.replaceAll(RegExp(r'\.ipynb$'), '');
    final reopen = ctl.leaving ? 'Discard changes' : 'Open again';
    Widget option(String title, String text) => Padding(
      padding: const EdgeInsets.only(top: HdsSpace.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(title, style: context.text.titleSmall),
          const SizedBox(height: HdsSpace.xxs),
          Text(text, style: TextStyle(color: c.textMuted)),
        ],
      ),
    );
    return HdsDialog(
      key: const ValueKey<String>('nb-conflict'),
      title: 'This notebook changed on disk',
      width: HdsSize.dialogLg,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            'Something else, such as a Git pull or Jupyter, changed "$name" after you opened it here. '
            '${ctl.dirty ? 'Your changes are not saved yet; they are still in the editor.' : 'You have no unsaved changes.'}',
          ),
          if (ctl.dirty) ...<Widget>[
            option(
              'Save a copy',
              'Keeps both: your version goes to a new notebook, and the one on disk stays as it is. You review and trust the copy before it runs.',
            ),
            option(
              'Overwrite',
              'Saves your version. The one on disk is first copied to "notebooks/.history". If its code is different, you '
                  'review and trust the notebook again before it runs.',
            ),
          ],
          option(
            reopen,
            ctl.dirty
                ? 'Keeps the version on disk. Your unsaved changes are lost.'
                : 'Shows the version on disk, so that you can review it.',
          ),
        ],
      ),
      leadingActions: <Widget>[
        TextButton(
          key: const ValueKey<String>('nb-conflict-later'),
          onPressed: () => Navigator.pop(context),
          child: const Text('Keep editing'),
        ),
      ],
      actions: <Widget>[
        if (ctl.dirty) ...<Widget>[
          OutlinedButton(key: const ValueKey<String>('nb-conflict-reopen'), onPressed: _choice(ctl.discardChanges), child: Text(reopen)),
          OutlinedButton(
            key: const ValueKey<String>('nb-conflict-overwrite'),
            onPressed: _choice(ctl.overwriteFile),
            child: const Text('Overwrite'),
          ),
          FilledButton(key: const ValueKey<String>('nb-conflict-copy'), onPressed: _choice(ctl.saveCopy), child: const Text('Save a copy')),
        ] else
          FilledButton(key: const ValueKey<String>('nb-conflict-reopen'), onPressed: _choice(ctl.discardChanges), child: Text(reopen)),
      ],
    );
  }
}
