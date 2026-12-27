import 'dart:async';
import 'dart:ui' show SemanticsRole;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../tokens.dart';
import 'dot.dart';
import 'focus_ring.dart';

/// Semantic tone of a badge, dot or stat.
enum HdsTone { neutral, accent, success, warning, danger, info }

extension HdsToneColors on HdsTone {
  /// The tone's foreground colour.
  Color color(HdsColors c) => switch (this) {
    HdsTone.neutral => c.textMuted,
    HdsTone.accent => c.accent,
    HdsTone.success => c.success,
    HdsTone.warning => c.warning,
    HdsTone.danger => c.danger,
    HdsTone.info => c.info,
  };

  /// The tone's quiet background. It is painted over the panel colour, so the
  /// state of the row behind a badge never changes its contrast.
  Color tint(HdsColors c) => this == HdsTone.neutral ? c.panelAlt : Color.alphaBlend(color(c).withValues(alpha: 0.12), c.panel);
}

/// Title row at the top of a workspace: icon, title, subtitle and actions,
/// with an optional row below (tabs, filters). Actions that do not fit beside
/// the title wrap, and under 600 px they all move below it.
class WorkspaceHeader extends StatelessWidget {
  const WorkspaceHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.icon,
    this.actions = const <Widget>[],
    this.bottom,
    this.leading,
  });

  final String title;
  final String? subtitle;
  final IconData? icon;
  final List<Widget> actions;
  final Widget? bottom;

  /// Replaces the icon, for example with a back button.
  final Widget? leading;

  /// What the title keeps when there are many actions.
  static const double _titleRoom = 200;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return Container(
      decoration: BoxDecoration(
        color: c.panel,
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(HdsSpace.xxl, HdsSpace.xl, HdsSpace.xxl, HdsSpace.lg),
            child: LayoutBuilder(
              builder: (BuildContext context, BoxConstraints box) {
                final heading = Row(
                  children: <Widget>[
                    if (leading != null) ...<Widget>[leading!, const SizedBox(width: HdsSpace.md)] else if (icon != null) ...<Widget>[
                      Icon(icon, size: HdsSize.iconLg, color: c.textMuted),
                      const SizedBox(width: HdsSpace.md),
                    ],
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.titleLarge),
                          if (subtitle != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(
                                subtitle!,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: context.text.bodySmall?.copyWith(color: c.textMuted),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                );
                if (actions.isEmpty) {
                  return heading;
                }
                final narrow = box.maxWidth < 600;
                final buttons = Wrap(
                  alignment: narrow ? WrapAlignment.start : WrapAlignment.end,
                  spacing: HdsSpace.md,
                  runSpacing: HdsSpace.md,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: actions,
                );
                if (narrow) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      heading,
                      const SizedBox(height: HdsSpace.md),
                      buttons,
                    ],
                  );
                }
                return Row(
                  children: <Widget>[
                    Expanded(child: heading),
                    const SizedBox(width: HdsSpace.lg),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: box.maxWidth - HdsSpace.lg - _titleRoom),
                      child: buttons,
                    ),
                  ],
                );
              },
            ),
          ),
          ?bottom,
        ],
      ),
    );
  }
}

/// A square tile holding an icon on a neutral background. Only a tone that
/// is a state colours the icon.
class IconTile extends StatelessWidget {
  const IconTile({super.key, required this.icon, this.size = 32, this.tone = HdsTone.neutral});

  final IconData icon;
  final double size;
  final HdsTone tone;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(color: c.selection, borderRadius: BorderRadius.circular(HdsRadius.md)),
      child: Icon(icon, size: size * 0.5, color: tone == HdsTone.accent ? c.textMuted : tone.color(c)),
    );
  }
}

/// A section of a page: a title with an optional description and actions, a
/// hairline, and the content on the page itself. [framed] puts it in a
/// bordered panel, for content that must stand apart from its surroundings.
class SectionCard extends StatelessWidget {
  const SectionCard({
    super.key,
    required this.title,
    this.description,
    this.icon,
    this.trailing = const <Widget>[],
    required this.child,
    this.padding = const EdgeInsets.all(HdsSpace.xl),
    this.framed = false,
  });

  final String title;
  final String? description;
  final IconData? icon;
  final List<Widget> trailing;
  final Widget child;
  final EdgeInsetsGeometry padding;
  final bool framed;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return Material(
      type: framed ? MaterialType.canvas : MaterialType.transparency,
      color: framed ? c.panel : null,
      shape: framed
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(HdsRadius.md),
              side: BorderSide(color: c.border),
            )
          : null,
      clipBehavior: framed ? Clip.antiAlias : Clip.none,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            padding: const EdgeInsets.fromLTRB(HdsSpace.xl, HdsSpace.lg, HdsSpace.xl, HdsSpace.md),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: c.border)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (icon != null) ...<Widget>[
                  // Level with the title, not with the whole block.
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(icon, size: HdsSize.iconMd, color: c.textMuted),
                  ),
                  const SizedBox(width: HdsSpace.md),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(title, style: context.text.titleSmall),
                      if (description != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(description!, style: context.text.bodySmall?.copyWith(color: c.textMuted)),
                        ),
                    ],
                  ),
                ),
                ...trailing,
              ],
            ),
          ),
          Padding(padding: padding, child: child),
        ],
      ),
    );
  }
}

/// A figure with a label, for overview dashboards. Values come from real
/// state only; there is no placeholder value.
class StatTile extends StatelessWidget {
  const StatTile({
    super.key,
    required this.label,
    required this.value,
    required this.icon,
    this.caption,
    this.onTap,
    this.tone = HdsTone.neutral,
  });

  final String label;
  final String value;
  final IconData icon;
  final String? caption;
  final VoidCallback? onTap;
  final HdsTone tone;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final state = tone != HdsTone.neutral && tone != HdsTone.accent;
    final quiet = context.text.bodySmall?.copyWith(color: c.textMuted);
    final body = Padding(
      padding: const EdgeInsets.all(HdsSpace.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(icon, size: HdsSize.iconSm, color: state ? tone.color(c) : c.textMuted),
              const SizedBox(width: HdsSpace.sm),
              Expanded(
                child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: quiet),
              ),
            ],
          ),
          const SizedBox(height: HdsSpace.xs),
          Text(value, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.text.titleLarge),
          if (caption != null) Text(caption!, maxLines: 1, overflow: TextOverflow.ellipsis, style: quiet),
        ],
      ),
    );
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(HdsRadius.md),
        border: Border.all(color: c.border),
      ),
      child: onTap == null
          ? DecoratedBox(
              decoration: BoxDecoration(color: c.panel, borderRadius: BorderRadius.circular(HdsRadius.md)),
              child: body,
            )
          : HdsPressable(onPressed: onTap, fill: c.panel, hoverColor: c.hover, child: body),
    );
  }
}

/// A small label with a tone, for statuses (Connected, Read-only, Error…).
/// Its background is opaque, so it reads the same on a hovered or selected row.
class StatusBadge extends StatelessWidget {
  const StatusBadge({super.key, required this.label, this.tone = HdsTone.neutral, this.icon, this.dot = false});

  final String label;
  final HdsTone tone;
  final IconData? icon;

  /// Shows a coloured dot before the label.
  final bool dot;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final color = tone.color(c);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.sm, vertical: 1),
      decoration: BoxDecoration(
        color: tone.tint(c),
        borderRadius: BorderRadius.circular(HdsRadius.sm),
        border: Border.all(color: tone == HdsTone.neutral ? c.borderInput : color.withValues(alpha: 0.3)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (dot) ...<Widget>[HdsDot(color: color, size: 6), const SizedBox(width: HdsSpace.xs)],
          if (icon != null) ...<Widget>[Icon(icon, size: 12, color: color), const SizedBox(width: 4)],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.text.labelMedium?.copyWith(fontSize: HdsType.chip, color: color),
            ),
          ),
        ],
      ),
    );
  }
}

/// Label–value rows, aligned in two columns.
class KeyValueTable extends StatelessWidget {
  const KeyValueTable({super.key, required this.rows, this.labelWidth = 170, this.selectable = false});

  final List<(String, String)> rows;
  final double labelWidth;

  /// Values can be selected and copied.
  final bool selectable;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        for (var i = 0; i < rows.length; i++)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 6),
            decoration: BoxDecoration(
              border: i == rows.length - 1 ? null : Border(bottom: BorderSide(color: c.border.withValues(alpha: 0.6))),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                SizedBox(
                  width: labelWidth,
                  child: Text(rows[i].$1, style: context.text.bodyMedium?.copyWith(color: c.textMuted)),
                ),
                Expanded(child: selectable ? SelectableText(rows[i].$2) : Text(rows[i].$2)),
              ],
            ),
          ),
      ],
    );
  }
}

/// A setting: title and description on the left, its control on the right.
/// Tapping the row toggles [onTap] when given.
class SettingRow extends StatelessWidget {
  const SettingRow({super.key, required this.title, this.description, required this.control, this.onTap, this.divider = true});

  final String title;
  final String? description;
  final Widget control;
  final VoidCallback? onTap;

  /// Draws a hairline below the row.
  final bool divider;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return InkWell(
      onTap: onTap,
      // The control itself takes the keyboard focus; the row is a bigger
      // target for the pointer.
      canRequestFocus: false,
      hoverColor: onTap == null ? Colors.transparent : c.chromeHover,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: HdsSpace.lg),
        decoration: BoxDecoration(
          border: divider ? Border(bottom: BorderSide(color: c.border.withValues(alpha: 0.6))) : null,
        ),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(title, style: context.text.bodyMedium?.copyWith(fontWeight: FontWeight.w500)),
                  if (description != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(description!, style: context.text.bodySmall?.copyWith(color: c.textMuted)),
                    ),
                ],
              ),
            ),
            const SizedBox(width: HdsSpace.xl),
            control,
          ],
        ),
      ),
    );
  }
}

/// A compact switch sized for dense settings rows.
class HdsSwitch extends StatelessWidget {
  const HdsSwitch({super.key, required this.value, required this.onChanged, this.semanticLabel});

  final bool value;
  final ValueChanged<bool>? onChanged;
  final String? semanticLabel;

  @override
  // Merged, so the label and the switch's toggle are one node that a screen
  // reader announces and activates together.
  Widget build(BuildContext context) => MergeSemantics(
    child: Semantics(
      label: semanticLabel,
      child: SizedBox(
        width: 40,
        height: 24,
        child: FittedBox(
          fit: BoxFit.contain,
          child: Switch(value: value, onChanged: onChanged),
        ),
      ),
    ),
  );
}

/// A toolbar button with an icon and a short label. [primary] buttons are
/// filled with gold; use one per region.
class ToolbarButton extends StatelessWidget {
  const ToolbarButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.tooltip,
    this.primary = false,
    this.active = false,
    this.showLabel = true,
    this.color,
  });

  final IconData icon;
  final String label;

  /// When false only the icon shows (for narrow toolbars); the label then
  /// becomes the tooltip if none is given.
  final bool showLabel;

  /// Shows the button as switched on (a toggle such as a visible panel).
  final bool active;
  final VoidCallback? onPressed;
  final String? tooltip;
  final bool primary;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final enabled = onPressed != null;
    final filled = primary && enabled;
    final fg = !enabled
        ? c.textMuted
        : primary
        ? c.onAccentFill
        : color ?? c.text;
    final iconColor = filled || !enabled
        ? fg
        : active
        ? c.accent
        : color ?? c.textMuted;
    return HdsPressable(
      onPressed: onPressed,
      tooltip: tooltip ?? (showLabel ? null : label),
      semanticsLabel: label,
      toggled: active ? true : null,
      fill: filled
          ? c.accentFill
          : active || primary
          ? c.selection
          : null,
      hoverColor: filled ? c.onAccentFill.withValues(alpha: 0.08) : c.hover,
      ringColor: filled ? c.text : null,
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.md),
      child: ExcludeSemantics(
        child: SizedBox(
          height: HdsSize.iconButton,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(icon, size: HdsSize.iconMd, color: iconColor),
              if (showLabel) ...<Widget>[
                const SizedBox(width: HdsSpace.sm),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.text.labelLarge?.copyWith(color: fg),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// A compact row of underlined tabs for switching views inside a panel
/// (a lighter alternative to a segmented button).
///
/// Tab reaches the selected tab; the arrow keys, Home and End switch. Tabs
/// that do not fit are reached by scrolling.
class HdsViewTabs extends StatefulWidget {
  const HdsViewTabs({super.key, required this.labels, required this.selected, required this.onChanged, this.counts, this.icons});

  final List<String> labels;
  final int selected;
  final ValueChanged<int> onChanged;

  /// Optional count shown after each label.
  final List<int?>? counts;

  /// Optional icon shown before each label.
  final List<IconData>? icons;

  @override
  State<HdsViewTabs> createState() => _HdsViewTabsState();
}

class _HdsViewTabsState extends State<HdsViewTabs> {
  final List<FocusNode> _nodes = <FocusNode>[];

  @override
  void initState() {
    super.initState();
    _syncNodes();
  }

  @override
  void didUpdateWidget(HdsViewTabs oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncNodes();
  }

  void _syncNodes() {
    while (_nodes.length < widget.labels.length) {
      _nodes.add(FocusNode(debugLabel: 'view tab ${_nodes.length}'));
    }
    while (_nodes.length > widget.labels.length) {
      _nodes.removeLast().dispose();
    }
    // Only the selected tab is a stop of the Tab key.
    for (var i = 0; i < _nodes.length; i++) {
      _nodes[i].skipTraversal = i != widget.selected;
    }
  }

  @override
  void dispose() {
    for (final n in _nodes) {
      n.dispose();
    }
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    final from = _nodes.indexWhere((FocusNode n) => n.hasFocus);
    if (event is KeyUpEvent || from < 0) {
      return KeyEventResult.ignored;
    }
    final last = _nodes.length - 1;
    final to = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowLeft => from == 0 ? last : from - 1,
      LogicalKeyboardKey.arrowRight => from == last ? 0 : from + 1,
      LogicalKeyboardKey.home => 0,
      LogicalKeyboardKey.end => last,
      _ => null,
    };
    if (to == null) {
      return KeyEventResult.ignored;
    }
    _nodes[to].requestFocus();
    if (to != widget.selected) {
      widget.onChanged(to);
    }
    final target = _nodes[to].context;
    if (target != null) {
      unawaited(Scrollable.ensureVisible(target, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd));
      unawaited(Scrollable.ensureVisible(target, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart));
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return Container(
      height: HdsSize.headerHeight,
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.sm),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: SingleChildScrollView(
          primary: false,
          scrollDirection: Axis.horizontal,
          child: Focus(
            canRequestFocus: false,
            skipTraversal: true,
            onKeyEvent: _onKey,
            child: Semantics(
              container: true,
              explicitChildNodes: true,
              role: widget.labels.isEmpty ? SemanticsRole.none : SemanticsRole.tabBar,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[for (var i = 0; i < widget.labels.length; i++) _tab(context, i)],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _tab(BuildContext context, int i) {
    final c = context.hds;
    final on = i == widget.selected;
    final count = widget.counts != null && i < widget.counts!.length ? widget.counts![i] : null;
    final icon = widget.icons != null && i < widget.icons!.length ? widget.icons![i] : null;
    return HdsPressable(
      focusNode: _nodes[i],
      onPressed: () => widget.onChanged(i),
      semanticsRole: SemanticsRole.tab,
      selected: on,
      fill: Colors.transparent,
      hoverColor: c.hover,
      radius: HdsRadius.sm,
      child: Container(
        height: HdsSize.headerHeight - 1,
        padding: const EdgeInsets.symmetric(horizontal: HdsSpace.md),
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: on ? c.accent : Colors.transparent, width: 2)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (icon != null) ...<Widget>[
              Icon(icon, size: HdsSize.iconSm, color: on ? c.accent : c.textMuted),
              const SizedBox(width: HdsSpace.sm),
            ],
            Text(widget.labels[i], style: context.text.labelLarge?.copyWith(color: on ? c.text : c.textMuted)),
            if (count != null) ...<Widget>[
              const SizedBox(width: HdsSpace.sm),
              Text('$count', style: context.text.bodySmall?.copyWith(color: c.textMuted)),
            ],
          ],
        ),
      ),
    );
  }
}
