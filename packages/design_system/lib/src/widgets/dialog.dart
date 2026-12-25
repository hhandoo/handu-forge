import 'package:material_ui/material_ui.dart';

import '../tokens.dart';
import 'toolbar.dart';

/// The app's dialog: a title with a close button, content that scrolls when
/// the window is short, and an action row that always stays visible. Show it
/// with [showDialog].
///
/// The close button and Esc return null, like Cancel. Where that must not
/// happen, for example while something is being written, set [closable] to
/// false: the button is then disabled and Esc does nothing. Pass
/// `barrierDismissible: false` to [showDialog] as well if a click beside the
/// dialog should not close it at other times. Enter is the caller's to handle
/// (`onSubmitted` of its fields).
class HdsDialog extends StatelessWidget {
  const HdsDialog({
    super.key,
    required this.title,
    required this.content,
    this.actions = const <Widget>[],
    this.leadingActions = const <Widget>[],
    this.width = HdsSize.dialogMd,
    this.onClose,
    this.closable = true,
    this.scrollable = true,
  });

  final String title;
  final Widget content;

  /// Right-aligned; the main action comes last.
  final List<Widget> actions;

  /// At the left of the action row, for something beside the matter.
  final List<Widget> leadingActions;
  final double width;

  /// What the close button does instead of closing the dialog with null.
  final VoidCallback? onClose;
  final bool closable;

  /// False when [content] scrolls by itself (a list, an editor). It then gets
  /// the height that is left.
  final bool scrollable;

  static const double _margin = 24;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final body = Padding(padding: const EdgeInsets.all(HdsSpace.xl), child: content);
    Widget group(List<Widget> children, WrapAlignment alignment) => Wrap(
      spacing: HdsSpace.md,
      runSpacing: HdsSpace.md,
      alignment: alignment,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: children,
    );
    return PopScope<Object?>(
      canPop: closable,
      child: Dialog(
        // The box below draws the surface, because its shadow needs one.
        backgroundColor: Colors.transparent,
        shape: const RoundedRectangleBorder(),
        insetPadding: const EdgeInsets.all(_margin),
        constraints: BoxConstraints(maxWidth: width),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: c.popover,
            borderRadius: BorderRadius.circular(HdsRadius.xl),
            border: Border.all(color: c.border),
            boxShadow: HdsElevation.dialog,
          ),
          child: Material(
            type: MaterialType.transparency,
            child: Semantics(
              scopesRoute: true,
              namesRoute: true,
              explicitChildNodes: true,
              label: title,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(HdsSpace.xl, HdsSpace.lg, HdsSpace.md, HdsSpace.lg),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: Semantics(
                            header: true,
                            child: Text(
                              title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).dialogTheme.titleTextStyle,
                            ),
                          ),
                        ),
                        const SizedBox(width: HdsSpace.md),
                        ToolbarIconButton(
                          icon: Icons.close,
                          tooltip: 'Close',
                          onPressed: closable ? onClose ?? () => Navigator.maybePop(context) : null,
                        ),
                      ],
                    ),
                  ),
                  Container(height: 1, color: c.border),
                  Flexible(child: scrollable ? SingleChildScrollView(primary: false, child: body) : body),
                  if (actions.isNotEmpty || leadingActions.isNotEmpty) ...<Widget>[
                    Container(height: 1, color: c.border),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.xl, vertical: HdsSpace.lg),
                      child: leadingActions.isEmpty
                          ? group(actions, WrapAlignment.end)
                          : OverflowBar(
                              alignment: MainAxisAlignment.spaceBetween,
                              spacing: HdsSpace.md,
                              overflowSpacing: HdsSpace.md,
                              children: <Widget>[group(leadingActions, WrapAlignment.start), group(actions, WrapAlignment.end)],
                            ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
