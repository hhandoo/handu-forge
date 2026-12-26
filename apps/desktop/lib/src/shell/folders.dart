import 'dart:io';

import 'package:url_launcher/url_launcher.dart';

/// Shows a folder in the desktop's file manager; false when it could not.
Future<bool> openFolder(String path) async {
  try {
    return await launchUrl(Uri.directory(path));
  } on Object {
    return false; // No file manager answered.
  }
}

/// [path], or the nearest folder above it that exists: a file dialog opens
/// elsewhere when it is given a folder that is not there yet, such as the one
/// for projects before the first project. Null when there is none.
Future<String?> nearestFolder(String path) async {
  var dir = Directory(path.trim());
  if (dir.path.isEmpty || !dir.isAbsolute) {
    return null;
  }
  while (!await dir.exists()) {
    final parent = dir.parent;
    if (parent.path == dir.path) {
      return null;
    }
    dir = parent;
  }
  return dir.path;
}
