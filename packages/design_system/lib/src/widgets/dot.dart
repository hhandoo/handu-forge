import 'package:material_ui/material_ui.dart';

/// A small filled circle for a state. Colour alone says nothing to many
/// people, so give it a [semanticsLabel] or put a word beside it.
class HdsDot extends StatelessWidget {
  const HdsDot({super.key, required this.color, this.size = 8, this.semanticsLabel});

  final Color color;
  final double size;
  final String? semanticsLabel;

  @override
  Widget build(BuildContext context) => Semantics(
    label: semanticsLabel,
    child: Container(
      width: size,
      height: size,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    ),
  );
}
