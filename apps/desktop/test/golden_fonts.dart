import 'dart:io';

import 'package:flutter/services.dart';

/// Loads the bundled IBM Plex Sans and Mono fonts, and the Material icon
/// font from the Flutter SDK, so golden images show real text and icons
/// instead of the test font's boxes.
///
/// [fontsDir] is the design system's `fonts` folder, relative to the
/// directory the tests run in.
Future<void> loadGoldenFonts(String fontsDir) async {
  Future<ByteData> read(String path) async => ByteData.sublistView(await File(path).readAsBytes());

  Future<void> family(List<String> names, List<String> files) async {
    for (final name in names) {
      final loader = FontLoader(name);
      for (final f in files) {
        loader.addFont(read('$fontsDir/$f.ttf'));
      }
      await loader.load();
    }
  }

  await family(
    <String>['packages/design_system/IBM Plex Sans'],
    <String>['IBMPlexSans-Regular', 'IBMPlexSans-Italic', 'IBMPlexSans-Medium', 'IBMPlexSans-SemiBold', 'IBMPlexSans-Bold'],
  );
  await family(
    <String>['packages/design_system/IBM Plex Mono'],
    <String>['IBMPlexMono-Regular', 'IBMPlexMono-Medium', 'IBMPlexMono-SemiBold', 'IBMPlexMono-Bold'],
  );

  // flutter_tester lives in <sdk>/bin/cache/artifacts/engine/<platform>/.
  final artifacts = File(Platform.resolvedExecutable).parent.parent.parent.path;
  final icons = File('$artifacts/material_fonts/MaterialIcons-Regular.otf');
  if (!icons.existsSync()) {
    throw StateError('Material icon font not found at ${icons.path}');
  }
  await (FontLoader('MaterialIcons')..addFont(read(icons.path))).load();
}
