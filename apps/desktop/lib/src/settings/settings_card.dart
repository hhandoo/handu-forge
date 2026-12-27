import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

/// One section of the Settings page.
class SettingsCard extends StatelessWidget {
  const SettingsCard({
    super.key,
    required this.title,
    this.titled = true,
    required this.icon,
    this.description,
    this.trailing = const <Widget>[],
    required this.children,
  });

  final String title;

  /// False where the page already says [title].
  final bool titled;
  final IconData icon;
  final String? description;
  final List<Widget> trailing;
  final List<Widget> children;

  static const EdgeInsets _padding = EdgeInsets.symmetric(horizontal: HdsSpace.xl, vertical: HdsSpace.sm);

  @override
  Widget build(BuildContext context) {
    final content = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children);
    return Align(
      alignment: Alignment.topLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 900),
        child: titled
            ? SectionCard(title: title, icon: icon, description: description, trailing: trailing, padding: _padding, child: content)
            : Padding(padding: _padding, child: content),
      ),
    );
  }
}
