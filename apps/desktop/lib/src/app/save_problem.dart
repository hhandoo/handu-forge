import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../connections/connection_dialogs.dart' show confirmAction;

/// Says why the open document is not saved, and what can be done with the
/// edits. The document stays open and can still be edited.
class SaveProblem extends StatelessWidget {
  const SaveProblem({
    super.key,
    required this.kind,
    required this.name,
    required this.error,
    required this.onRetry,
    required this.onExport,
    required this.onDiscard,
  });

  /// What it is in the middle of a sentence, such as `recipe`; also the
  /// start of the keys.
  final String kind;
  final String name;
  final String error;

  /// Null while it cannot be done.
  final VoidCallback? onRetry;
  final VoidCallback? onExport;

  /// Called once the person confirmed.
  final VoidCallback? onDiscard;

  Future<void> _discard(BuildContext context) async {
    final ok = await confirmAction(
      context,
      title: 'Discard the unsaved changes to "$name"?',
      message: 'The $kind closes. Its file keeps what was saved last.',
      confirm: 'Discard',
      destructive: true,
    );
    if (ok) {
      onDiscard?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return Container(
      key: ValueKey<String>('$kind-save-problem'),
      decoration: BoxDecoration(
        color: c.panel,
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg, vertical: HdsSpace.sm),
      child: Row(
        children: <Widget>[
          Icon(Icons.error_outline, size: HdsSize.iconMd, color: c.danger),
          const SizedBox(width: HdsSpace.md),
          Expanded(
            // A small window cuts the end of a long reason, which often matters most.
            child: Tooltip(
              message: error,
              child: Text('Your changes are still here, but this $kind is not saved: $error', maxLines: 3, overflow: TextOverflow.ellipsis),
            ),
          ),
          const SizedBox(width: HdsSpace.md),
          TextButton(
            key: ValueKey<String>('$kind-save-discard'),
            onPressed: onDiscard == null ? null : () => _discard(context),
            child: const Text('Discard…'),
          ),
          TextButton(key: ValueKey<String>('$kind-save-export'), onPressed: onExport, child: const Text('Export…')),
          const SizedBox(width: HdsSpace.sm),
          FilledButton(key: ValueKey<String>('$kind-save-retry'), onPressed: onRetry, child: const Text('Retry')),
        ],
      ),
    );
  }
}
