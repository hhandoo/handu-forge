import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

/// Pythons, environments and their packages.
class PythonPage extends StatefulWidget {
  const PythonPage({super.key});

  @override
  State<PythonPage> createState() => _PythonPageState();
}

class _PythonPageState extends State<PythonPage> {
  @override
  Widget build(BuildContext context) => const WorkspaceHeader(title: 'Python', subtitle: 'Environments and their packages');
}
