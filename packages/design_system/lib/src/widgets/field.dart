import 'package:material_ui/material_ui.dart';

import '../tokens.dart';

/// A labelled control in a form: the label above it, help or the error below.
///
/// The label is also the control's accessible name, so do not repeat it in
/// the control's own decoration. An error turns the outline of a text field
/// inside red and is announced when it appears.
class HdsField extends StatelessWidget {
  const HdsField({super.key, required this.label, required this.child, this.helper, this.error, this.required = false, this.trailing});

  final String label;
  final Widget child;

  /// One line of help; the [error] takes its place.
  final String? helper;
  final String? error;

  /// Marks the label with a star and tells screen readers.
  final bool required;

  /// Beside the control, for example "Browse". It is not part of the control,
  /// so it keeps its own name.
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final theme = Theme.of(context);
    final deco = theme.inputDecorationTheme;
    // The Theme is there without an error too: if it came and went, the
    // control would be built anew and lose its focus and typed text.
    final control = Theme(
      data: error == null
          ? theme
          : theme.copyWith(
              inputDecorationTheme: deco.copyWith(
                enabledBorder: deco.errorBorder,
                focusedBorder: deco.focusedErrorBorder,
                border: deco.errorBorder,
              ),
            ),
      child: Semantics(label: label, isRequired: required ? true : null, child: child),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        ExcludeSemantics(
          child: Text.rich(
            TextSpan(
              text: label,
              children: <InlineSpan>[
                if (required)
                  TextSpan(
                    text: ' *',
                    style: TextStyle(color: c.textMuted),
                  ),
              ],
            ),
            style: context.text.labelMedium,
          ),
        ),
        const SizedBox(height: HdsSpace.xs),
        if (trailing == null)
          control
        else
          Row(
            children: <Widget>[
              Expanded(child: control),
              const SizedBox(width: HdsSpace.md),
              trailing!,
            ],
          ),
        if (error != null)
          Padding(
            padding: const EdgeInsets.only(top: HdsSpace.xs),
            child: Semantics(
              container: true,
              liveRegion: true,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.only(top: 2, right: HdsSpace.xs),
                    child: Icon(Icons.error_outline, size: 12, color: c.danger),
                  ),
                  Expanded(
                    child: Text(error!, style: context.text.bodySmall?.copyWith(color: c.danger)),
                  ),
                ],
              ),
            ),
          )
        else if (helper != null)
          Padding(
            padding: const EdgeInsets.only(top: HdsSpace.xs),
            child: Text(helper!, style: context.text.bodySmall?.copyWith(color: c.textMuted)),
          ),
      ],
    );
  }
}
