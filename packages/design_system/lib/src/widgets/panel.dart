import 'package:material_ui/material_ui.dart';

import '../tokens.dart';
import 'section_label.dart';

/// Compact panel title bar with optional trailing actions.
class PanelHeader extends StatelessWidget {
  const PanelHeader({super.key, required this.title, this.actions = const <Widget>[], this.leading});

  final String title;
  final List<Widget> actions;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return Container(
      height: HdsSize.headerHeight,
      padding: const EdgeInsets.only(left: HdsSpace.lg, right: HdsSpace.xs),
      decoration: BoxDecoration(
        color: c.panel,
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      child: Row(
        children: <Widget>[
          if (leading != null) ...<Widget>[leading!, const SizedBox(width: HdsSpace.sm)],
          Expanded(
            child: Align(alignment: AlignmentDirectional.centerStart, child: HdsSectionLabel(title)),
          ),
          ...actions,
        ],
      ),
    );
  }
}

/// A panel surface. Uses [Material] so list tiles and ink effects inside
/// it render correctly.
class HdsPanel extends StatelessWidget {
  const HdsPanel({super.key, required this.child, this.color});

  final Widget child;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Material(color: color ?? context.hds.panel, child: child);
  }
}
