import 'dart:io';

import 'package:design_system/design_system.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('styles name the bundled family with its package and the fallbacks without it', () {
    // The style a widget ends up with: Flutter adds the package's name to
    // fallback families too when `package:` is used, and then no system font
    // is ever found.
    final sans = HdsFonts.sansStyle(size: HdsType.body);
    expect(sans.fontFamily, 'packages/design_system/IBM Plex Sans');
    expect(sans.fontFamilyFallback, HdsFonts.sansFallback);
    final mono = HdsFonts.monoStyle();
    expect(mono.fontFamily, 'packages/design_system/IBM Plex Mono');
    expect(mono.fontFamilyFallback, HdsFonts.monoFallback);
    for (final name in <String>[...sans.fontFamilyFallback!, ...mono.fontFamilyFallback!]) {
      expect(name, isNot(startsWith('packages/')));
    }
  });

  test('every text style of the theme uses the bundled font and the fallbacks', () {
    final t = buildHdsTheme(Brightness.dark).textTheme;
    for (final s in <TextStyle?>[
      t.displaySmall,
      t.headlineMedium,
      t.headlineSmall,
      t.titleLarge,
      t.titleMedium,
      t.titleSmall,
      t.bodyLarge,
      t.bodyMedium,
      t.bodySmall,
      t.labelLarge,
      t.labelMedium,
      t.labelSmall,
    ]) {
      expect(s!.fontFamily, HdsFonts.sansFamily);
      expect(s.fontFamilyFallback, HdsFonts.sansFallback);
      expect(s.letterSpacing, 0);
    }
  });

  testWidgets('context.mono resolves to the code font with its fallbacks', (WidgetTester tester) async {
    late TextStyle mono;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildHdsTheme(Brightness.light),
        home: Builder(
          builder: (BuildContext context) {
            mono = context.mono;
            return const SizedBox();
          },
        ),
      ),
    );
    expect(mono.fontFamily, HdsFonts.monoFamily);
    expect(mono.fontFamilyFallback, HdsFonts.monoFallback);
  });

  test('every font file is declared, and the licence names both families', () async {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    for (final f in Directory('fonts').listSync().whereType<File>()) {
      expect(pubspec, contains('fonts/${f.uri.pathSegments.last}'));
    }
    LicenseRegistry.reset();
    HdsFonts.registerLicenses();
    final entries = await LicenseRegistry.licenses.toList();
    expect(entries.single.packages, <String>[HdsFonts.sans, HdsFonts.mono]);
    expect(entries.single.paragraphs.map((LicenseParagraph p) => p.text).join(' '), contains('Reserved Font Name "Plex"'));
  });
}
