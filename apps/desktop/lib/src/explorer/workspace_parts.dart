import 'dart:math' as math;

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

/// Small parts shared by the Explorer, Warehouse and Data preparation.

/// [n] with thousands separators: `1,234,567`.
String groupDigits(int n) => n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+$)'), (Match m) => ',');

/// [n] things in words: `1 row`, `1,200 rows`.
String countLabel(int n, String noun) => '${groupDigits(n)} $noun${n == 1 ? '' : 's'}';

/// A toolbar whose controls depend on the room there is. [builder] gets the
/// width at normal text size, so larger text hides labels earlier. It is
/// never less than [minWidth]: a narrower pane scrolls the toolbar sideways.
class FittedToolbar extends StatelessWidget {
  const FittedToolbar({super.key, required this.minWidth, required this.builder});

  final double minWidth;
  final List<Widget> Function(BuildContext context, double width) builder;

  @override
  Widget build(BuildContext context) => HdsToolbar(
    children: <Widget>[
      Expanded(
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints box) {
            final scale = math.max(1, MediaQuery.textScalerOf(context).scale(HdsType.body) / HdsType.body);
            final width = math.max(box.maxWidth, minWidth * scale);
            return SingleChildScrollView(
              primary: false,
              scrollDirection: Axis.horizontal,
              child: SizedBox(
                width: width,
                child: Row(children: builder(context, width / scale)),
              ),
            );
          },
        ),
      ),
    ],
  );
}

/// A search box as high as the buttons beside it.
class ToolbarSearch extends StatelessWidget {
  const ToolbarSearch({super.key, required this.controller, required this.hint, required this.onChanged, this.fieldKey});

  final TextEditingController controller;
  final String hint;
  final ValueChanged<String> onChanged;

  /// Key of the [TextField] itself.
  final Key? fieldKey;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: HdsSize.controlHeight,
    child: Semantics(
      label: hint,
      child: TextField(
        key: fieldKey,
        controller: controller,
        onChanged: onChanged,
        decoration: InputDecoration(
          hintText: hint,
          prefixIcon: const Icon(Icons.search, size: HdsSize.iconMd),
          prefixIconConstraints: const BoxConstraints(minWidth: HdsSize.iconButton),
          suffixIconConstraints: const BoxConstraints(minWidth: HdsSize.iconButton),
          suffixIcon: ListenableBuilder(
            listenable: controller,
            builder: (BuildContext context, _) => controller.text.isEmpty
                ? const SizedBox.shrink()
                : ToolbarIconButton(
                    icon: Icons.close,
                    tooltip: 'Clear search',
                    onPressed: () {
                      controller.clear();
                      onChanged('');
                    },
                  ),
          ),
        ),
      ),
    ),
  );
}

/// One line of facts under a view. Space separates them; the last one, often
/// a path, is cut off first.
class InfoLine extends StatelessWidget {
  const InfoLine({super.key, required this.parts, this.color});

  final List<String> parts;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return Container(
      constraints: const BoxConstraints(minHeight: HdsSize.statusBarHeight),
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.lg),
      alignment: AlignmentDirectional.centerStart,
      decoration: BoxDecoration(
        color: c.panel,
        border: Border(top: BorderSide(color: c.border)),
      ),
      child: Text.rich(
        TextSpan(
          children: <InlineSpan>[
            for (final (i, p) in parts.indexed) ...<InlineSpan>[
              if (i > 0) const WidgetSpan(child: SizedBox(width: HdsSpace.xl)),
              TextSpan(text: p),
            ],
          ],
        ),
        // The space between the facts is not text: without this they are read as one word.
        semanticsLabel: parts.join(', '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: context.text.bodySmall?.copyWith(color: color ?? c.textMuted),
      ),
    );
  }
}

/// A column's name with its type beside it, for menus.
class ColumnLabel extends StatelessWidget {
  const ColumnLabel({super.key, required this.name, required this.type});

  final String name;
  final String type;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: <Widget>[
      Flexible(child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis)),
      const SizedBox(width: HdsSpace.lg),
      Flexible(
        child: Text(
          type,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: context.mono.copyWith(fontSize: HdsType.small, color: context.hds.textMuted),
        ),
      ),
    ],
  );
}

/// What a [PopupMenuButton] shows when it stands for a toolbar button: an
/// icon, a label, and gold when it is the region's main action.
class MenuButtonFace extends StatelessWidget {
  const MenuButtonFace({super.key, required this.label, this.icon, this.enabled = true, this.primary = false, this.showLabel = true});

  final IconData? icon;
  final String label;
  final bool enabled;
  final bool primary;
  final bool showLabel;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final filled = primary && enabled;
    final ink = filled
        ? c.onAccentFill
        : enabled
        ? c.text
        : c.textMuted;
    final quiet = filled ? c.onAccentFill : c.textMuted;
    return Container(
      constraints: const BoxConstraints(minHeight: HdsSize.iconButton),
      padding: const EdgeInsets.only(left: HdsSpace.md, right: HdsSpace.xs),
      decoration: BoxDecoration(
        color: filled
            ? c.accentFill
            : primary
            ? c.selection
            : null,
        borderRadius: BorderRadius.circular(HdsRadius.md),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (icon != null) Icon(icon, size: HdsSize.iconMd, color: quiet),
          if (icon != null && showLabel) const SizedBox(width: HdsSpace.sm),
          if (showLabel) Text(label, style: context.text.labelLarge?.copyWith(color: ink)),
          Icon(Icons.arrow_drop_down, size: HdsSize.iconMd, color: quiet),
        ],
      ),
    );
  }
}

/// Draws the focus ring around a [PopupMenuButton] with a [MenuButtonFace],
/// which Material only tints.
class MenuButtonRing extends StatefulWidget {
  const MenuButtonRing({super.key, required this.child, this.filled = false});

  final Widget child;

  /// The face is gold, where the usual ring cannot be seen.
  final bool filled;

  @override
  State<MenuButtonRing> createState() => _MenuButtonRingState();
}

class _MenuButtonRingState extends State<MenuButtonRing> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onFocusChange: (bool v) => setState(() => _focused = v),
    child: HdsFocusRing(focused: _focused, color: widget.filled ? context.hds.text : null, child: widget.child),
  );
}

/// Asks for a name; null when closed without one.
Future<String?> askName(BuildContext context, {required String title, required String confirm, String initial = ''}) => showDialog<String>(
  context: context,
  builder: (_) => _NameDialog(title: title, confirm: confirm, initial: initial),
);

class _NameDialog extends StatefulWidget {
  const _NameDialog({required this.title, required this.confirm, required this.initial});

  final String title;
  final String confirm;
  final String initial;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final TextEditingController _name = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    if (name.isNotEmpty) {
      Navigator.pop(context, name);
    }
  }

  @override
  Widget build(BuildContext context) => HdsDialog(
    title: widget.title,
    width: HdsSize.dialogSm,
    content: HdsField(
      label: 'Name',
      child: TextField(
        key: const ValueKey<String>('ask-name'),
        controller: _name,
        autofocus: true,
        onChanged: (_) => setState(() {}),
        onSubmitted: (_) => _submit(),
      ),
    ),
    actions: <Widget>[
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(onPressed: _name.text.trim().isEmpty ? null : _submit, child: Text(widget.confirm)),
    ],
  );
}
