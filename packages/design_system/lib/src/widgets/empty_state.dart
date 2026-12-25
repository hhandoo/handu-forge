import 'package:material_ui/material_ui.dart';

import '../tokens.dart';

/// Centred message for a pane without content, with optional actions. The
/// first action should be a filled button, others outlined. It scrolls when
/// the pane is too short for it.
class EmptyState extends StatelessWidget {
  const EmptyState({super.key, required this.icon, required this.title, this.message, this.actions = const <Widget>[]});

  final IconData icon;
  final String title;
  final String? message;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    // The scroll view is as high as its content while that fits, so Center
    // places it in the middle; otherwise it takes the whole pane.
    return Center(
      child: SingleChildScrollView(
        primary: false,
        padding: const EdgeInsets.all(HdsSpace.xl),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(color: c.selection, borderRadius: BorderRadius.circular(HdsRadius.lg)),
                child: Icon(icon, size: HdsSize.iconEmpty, color: c.textMuted),
              ),
              const SizedBox(height: HdsSpace.lg),
              Text(title, style: context.text.titleSmall, textAlign: TextAlign.center),
              if (message != null) ...<Widget>[
                const SizedBox(height: HdsSpace.xs),
                Text(
                  message!,
                  style: context.text.bodyMedium?.copyWith(color: c.textMuted),
                  textAlign: TextAlign.center,
                ),
              ],
              if (actions.isNotEmpty) ...<Widget>[
                const SizedBox(height: HdsSpace.xl),
                Wrap(spacing: HdsSpace.md, runSpacing: HdsSpace.md, alignment: WrapAlignment.center, children: actions),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
