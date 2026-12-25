import 'package:material_ui/material_ui.dart';

import '../tokens.dart';

/// The keys of a shortcut, such as "Ctrl K", in a small outlined box.
class KeyHint extends StatelessWidget {
  const KeyHint(this.label, {super.key});

  final String label;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.xs, vertical: 1),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(HdsRadius.sm),
        border: Border.all(color: c.borderInput),
      ),
      child: Text(
        label,
        maxLines: 1,
        style: HdsFonts.monoStyle(size: HdsType.chip, color: c.textMuted, height: 1.3),
      ),
    );
  }
}
