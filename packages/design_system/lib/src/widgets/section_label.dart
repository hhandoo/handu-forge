import 'package:material_ui/material_ui.dart';

import '../tokens.dart';

/// The heading of a group in a panel or list: 12 px, quiet, in sentence case
/// exactly as given.
class HdsSectionLabel extends StatelessWidget {
  const HdsSectionLabel(this.text, {super.key, this.trailing, this.count});

  final String text;

  /// Shown at the right end, for example a small button.
  final Widget? trailing;

  /// How many things the group holds, after the text.
  final int? count;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final style = context.text.labelSmall?.copyWith(color: c.textMuted);
    final label = Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Flexible(
          child: Semantics(
            header: true,
            child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
          ),
        ),
        if (count != null) ...<Widget>[
          const SizedBox(width: HdsSpace.sm),
          Text('$count', style: style?.copyWith(fontWeight: FontWeight.w400)),
        ],
      ],
    );
    if (trailing == null) {
      return label;
    }
    return Row(
      children: <Widget>[
        Expanded(
          child: Align(alignment: AlignmentDirectional.centerStart, child: label),
        ),
        trailing!,
      ],
    );
  }
}
