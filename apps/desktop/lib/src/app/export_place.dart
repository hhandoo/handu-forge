import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../explorer/export_flow.dart' show confirmReplace;
import 'scope.dart';

/// A file to export to. [overwrite] is set only when the person agreed to
/// replace the one that is there; without it the engine refuses to.
typedef ExportPlace = ({String path, bool overwrite});

/// Asks where to export to, and before an existing file is replaced: not
/// every system's save dialog does. Null when the person cancels.
Future<ExportPlace?> askExportPlace(
  BuildContext context, {
  required String suggestedName,
  required String label,
  required List<String> extensions,
}) async {
  final path = await AppScope.of(context).dialogs.saveLocation(suggestedName: suggestedName, label: label, extensions: extensions);
  if (path == null || !context.mounted) {
    return null;
  }
  if (!File(path).existsSync()) {
    return (path: path, overwrite: false);
  }
  return await confirmReplace(context, path) ? (path: path, overwrite: true) : null;
}
