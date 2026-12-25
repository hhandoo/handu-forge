// Help > About: the build's own facts, the licenses, and only GitHub pages
// this build knows.
import 'package:design_system/design_system.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/engine/engine.dart';
import 'package:handu_forge/src/shell/about_dialog.dart';
import 'package:handu_forge/src/shell/brand.dart';
import 'package:material_ui/material_ui.dart';

import 'fake_engine.dart';

const UpdateSourceInfo _source = UpdateSourceInfo(
  configured: true,
  owner: 'owner',
  repository: 'repo',
  releasesPage: 'https://github.com/owner/repo/releases',
  canVerifyDownloads: true,
);

Future<List<String>> open(WidgetTester tester, {UpdateSourceInfo source = _source, Size size = const Size(1000, 700)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final urls = <String>[];
  await tester.pumpWidget(
    MaterialApp(
      theme: buildHdsTheme(Brightness.dark),
      home: Builder(
        builder: (BuildContext context) => TextButton(
          onPressed: () => showAboutHanduForge(context, info: FakeEngine.info, source: source, openUrl: urls.add),
          child: const Text('open'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return urls;
}

void main() {
  testWidgets('shows the name and the versions, and no company or copyright', (WidgetTester tester) async {
    await open(tester);
    const info = FakeEngine.info;
    expect(find.text('About handuFORGE'), findsOneWidget);
    expect(find.text(productName), findsOneWidget);
    expect(find.byType(BrandLogo), findsOneWidget);
    for (final fact in <String>[info.version, '${info.os} ${info.arch}', info.duckdbVersion]) {
      expect(find.widgetWithText(SelectableText, fact), findsOneWidget, reason: fact);
    }
    expect(find.text('Licensed under the Apache License 2.0.'), findsOneWidget);
    for (final unwanted in <Pattern>['Corporation', '©', 'Copyright', '·', info.tagline]) {
      expect(find.textContaining(unwanted), findsNothing, reason: '$unwanted');
    }
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(HdsDialog), findsNothing);
  });

  testWidgets('its links open the pages of this build', (WidgetTester tester) async {
    final urls = await open(tester);
    await tester.tap(find.text('Release notes'));
    await tester.tap(find.text('Report an issue'));
    expect(urls, <String>['https://github.com/owner/repo/releases', 'https://github.com/owner/repo/issues']);
  });

  testWidgets('a build without a release source has no links', (WidgetTester tester) async {
    await open(
      tester,
      source: const UpdateSourceInfo(configured: false, owner: '', repository: '', canVerifyDownloads: false),
    );
    expect(find.text('Release notes'), findsNothing);
    expect(find.text('Report an issue'), findsNothing);
  });

  testWidgets('opens the open-source licenses', (WidgetTester tester) async {
    await open(tester);
    await tester.tap(find.text('Open-source licenses'));
    await tester.pumpAndSettle();
    expect(find.byType(LicensePage), findsOneWidget);
  });

  testWidgets('fits the smallest window', (WidgetTester tester) async {
    await open(tester, size: const Size(800, 560));
    expect(tester.takeException(), isNull);
    expect(tester.getRect(find.text('Close')).bottom, lessThan(560));
  });
}
