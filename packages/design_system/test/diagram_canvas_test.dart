import 'dart:math' as math;

import 'package:design_system/design_system.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  test('fitting shows every box inside the viewport, never above 100 %', () {
    const viewport = Size(800, 600);
    final boxes = <Rect>[const Rect.fromLTWH(1000, 1000, 200, 80), const Rect.fromLTWH(3000, 2200, 200, 80)];
    final m = fitDiagram(boxes, viewport);
    for (final r in boxes) {
      final shown = MatrixUtils.transformRect(m, r);
      expect(Offset.zero & viewport, predicate<Rect>((Rect v) => v.contains(shown.topLeft) && v.contains(shown.bottomRight)));
    }
    final small = fitDiagram(<Rect>[const Rect.fromLTWH(0, 0, 100, 50)], viewport);
    expect(small.getMaxScaleOnAxis(), 1.0);
    expect(fitDiagram(const <Rect>[], viewport), Matrix4.identity());
  });

  test('fitting leaves the corner of the overview map free (HDS-199)', () {
    const map = DiagramMinimap.size;
    for (final viewport in const <Size>[Size(800, 600), Size(700, 1000), Size(1600, 400)]) {
      final corner = Rect.fromLTRB(viewport.width - map.width - 12, viewport.height - map.height - 12, viewport.width, viewport.height);
      for (final boxes in const <List<Rect>>[
        <Rect>[Rect.fromLTWH(0, 0, 200, 80), Rect.fromLTWH(1800, 900, 200, 80)],
        <Rect>[Rect.fromLTWH(0, 0, 200, 80), Rect.fromLTWH(300, 1500, 200, 80)],
        <Rect>[Rect.fromLTWH(0, 0, 200, 80), Rect.fromLTWH(1500, 0, 200, 300)],
      ]) {
        final m = fitDiagram(boxes, viewport);
        for (final b in boxes) {
          final shown = MatrixUtils.transformRect(m, b);
          expect(shown.overlaps(corner), isFalse, reason: '$b in $viewport');
          expect((Offset.zero & viewport).expandToInclude(shown), Offset.zero & viewport, reason: '$b in $viewport');
        }
      }
    }
  });

  test('fitting uses the whole viewport when no box comes near the map, or there is none', () {
    const viewport = Size(800, 600);
    const near = <Rect>[Rect.fromLTWH(0, 0, 200, 80)];
    expect(MatrixUtils.transformRect(fitDiagram(near, viewport), near.single).center, const Offset(400, 300));
    const wide = <Rect>[Rect.fromLTWH(0, 0, 200, 80), Rect.fromLTWH(1800, 900, 200, 80)];
    // 2000 by 980 with a margin of 40 on each side.
    expect(fitDiagram(wide, const Size(300, 200)).getMaxScaleOnAxis(), closeTo(0.2, 1e-9));
    expect(fitDiagram(wide, viewport, overview: false).getMaxScaleOnAxis(), closeTo(800 / 2080, 1e-9));
  });

  test('centring puts a box in the middle of the viewport at the given zoom', () {
    const viewport = Size(800, 600);
    const box = Rect.fromLTWH(500, 400, 100, 100);
    final shown = MatrixUtils.transformRect(centreDiagramOn(box, viewport, 2), box);
    expect(shown.center, const Offset(400, 300));
    expect(shown.width, 200);
    // A view that is zoomed out says so: buttons and the map go on from there.
    expect(centreDiagramOn(box, viewport, 0.5).getMaxScaleOnAxis(), 0.5);
  });

  testWidgets('the minimap moves the view to the point tapped', (WidgetTester tester) async {
    final transform = TransformationController();
    addTearDown(transform.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildHdsTheme(Brightness.light),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: DiagramMinimap(
              key: const ValueKey<String>('map'),
              boxes: const <Rect>[Rect.fromLTWH(0, 0, 200, 80), Rect.fromLTWH(2000, 1200, 200, 80)],
              transform: transform,
              viewport: const Size(800, 600),
            ),
          ),
        ),
      ),
    );
    final before = transform.value.clone();
    await tester.tapAt(tester.getRect(find.byKey(const ValueKey<String>('map'))).bottomRight - const Offset(10, 10));
    await tester.pump();
    expect(transform.value, isNot(before));
  });

  test('the index finds what a look at every box finds, also after moves', () {
    final rnd = math.Random(5);
    Rect any(double size) => Rect.fromLTWH(
      rnd.nextDouble() * 9000 - 1000,
      rnd.nextDouble() * 9000 - 1000,
      1 + rnd.nextDouble() * size,
      1 + rnd.nextDouble() * size,
    );
    final rects = <Rect>[for (var i = 0; i < 400; i++) any(900)];
    final index = DiagramIndex(rects);
    for (var round = 0; round < 300; round++) {
      final i = rnd.nextInt(rects.length);
      index.move(i, rects[i] = any(900));
      final area = any(round.isEven ? 600 : 8000);
      expect(index.query(area), <int>[
        for (var k = 0; k < rects.length; k++)
          if (rects[k].overlaps(area)) k,
      ]);
      final at = area.center;
      final hits = <int>[
        for (var k = 0; k < rects.length; k++)
          if (rects[k].contains(at)) k,
      ];
      expect(index.hit(at), hits.isEmpty ? null : hits.last);
    }
    expect(index.query(Rect.zero), isEmpty);
    expect(DiagramIndex(const <Rect>[]).hit(Offset.zero), isNull);
  });

  test('fitting goes as far out as it is told to', () {
    const wide = <Rect>[Rect.fromLTWH(0, 0, 200, 80), Rect.fromLTWH(20000, 0, 200, 80)];
    expect(fitDiagram(wide, const Size(800, 600)).getMaxScaleOnAxis(), closeTo(0.2, 1e-9));
    expect(fitDiagram(wide, const Size(800, 600), minScale: 0.03).getMaxScaleOnAxis(), closeTo(800 / 20280, 1e-9));
  });

  group('lazy boxes', () {
    late TransformationController transform;
    late List<String> events;
    late Set<int> built;
    const viewport = Size(800, 600);

    Widget canvas({Set<int> alwaysBuild = const <int>{}}) => MaterialApp(
      theme: buildHdsTheme(Brightness.dark),
      home: Align(
        alignment: Alignment.topLeft,
        child: SizedBox.fromSize(
          size: viewport,
          child: DiagramCanvas(
            transform: transform,
            sceneSize: const Size(40000, 40000),
            minScale: 0.03,
            onBackgroundTap: (Offset at) => events.add('background'),
            nodes: DiagramNodes(
              index: DiagramIndex(<Rect>[for (var i = 0; i < 1000; i++) Rect.fromLTWH((i % 40) * 400, (i ~/ 40) * 300, 240, 120)]),
              alwaysBuild: alwaysBuild,
              builder: (BuildContext context, int i, DiagramDetail detail) {
                built.add(i);
                return Text('$i ${detail.name}');
              },
              outline: (int i) => DiagramOutline(label: 'box $i', fill: Colors.black, border: Colors.white, text: Colors.white),
              onTap: (int i) => events.add('tap $i'),
              onDragStart: (int i) => events.add('drag $i'),
              onDragUpdate: (Offset by) => events.add('by'),
              onDragEnd: () => events.add('end'),
            ),
          ),
        ),
      ),
    );

    setUp(() {
      transform = TransformationController();
      events = <String>[];
      built = <int>{};
    });
    tearDown(() => transform.dispose());

    testWidgets('only those in view are built, and others when the view moves', (WidgetTester tester) async {
      await tester.pumpWidget(canvas());
      expect(built.length, lessThan(20));
      expect(find.text('0 full'), findsOneWidget);
      transform.value = centreDiagramOn(const Rect.fromLTWH(400, 6300, 240, 120), viewport, 1);
      await tester.pump();
      expect(find.text('841 full'), findsOneWidget);
      expect(find.text('0 full'), findsNothing);
      // A step that shows no other box builds nothing.
      built.clear();
      transform.value = transform.value.clone()..translateByDouble(1, 0, 0, 1);
      await tester.pump();
      expect(built, isEmpty);
      transform.value = centreDiagramOn(const Rect.fromLTWH(400, 6300, 240, 120), viewport, 0.4);
      await tester.pump();
      expect(find.text('841 compact'), findsOneWidget);
    });

    testWidgets('two fingers on a trackpad move the view, wherever they start', (WidgetTester tester) async {
      await tester.pumpWidget(canvas());
      for (final scale in const <double>[1, 0.1]) {
        // On the surface between the boxes, and on a box.
        for (final at in <Offset>[const Offset(320, 200) * scale, const Offset(520, 360) * scale]) {
          transform.value = Matrix4.identity()..scaleByDouble(scale, scale, scale, 1);
          await tester.pumpAndSettle();
          final before = transform.value.clone();
          final fingers = await tester.createGesture(kind: PointerDeviceKind.trackpad);
          await fingers.panZoomStart(at);
          await fingers.panZoomUpdate(at, pan: const Offset(-30, -30));
          await fingers.panZoomUpdate(at, pan: const Offset(-60, -60));
          await fingers.panZoomEnd();
          await tester.pumpAndSettle();
          expect(transform.value, isNot(before), reason: '$at at $scale');
          expect(events, isEmpty, reason: 'no box is dragged');
        }
      }
    });

    testWidgets('far out no box is built, and taps and drags still find them', (WidgetTester tester) async {
      transform.value = Matrix4.identity()..scaleByDouble(0.1, 0.1, 0.1, 1);
      await tester.pumpWidget(canvas());
      expect(built, isEmpty);
      // Box 41 is the second of the second row.
      const at = Offset(52, 36);
      await tester.tapAt(at);
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(32, 20));
      await tester.pumpAndSettle();
      expect(events, <String>['tap 41', 'background']);
      events.clear();
      final before = transform.value.clone();
      await tester.dragFrom(at, const Offset(60, 0));
      await tester.pumpAndSettle();
      expect(events.first, 'drag 41');
      expect(events.last, 'end');
      expect(transform.value, before, reason: 'the box was dragged, not the view');
      await tester.dragFrom(const Offset(32, 20), const Offset(-10, -60));
      await tester.pumpAndSettle();
      expect(transform.value, isNot(before));
      // A box that is being dragged keeps its widget.
      await tester.pumpWidget(canvas(alwaysBuild: const <int>{7}));
      expect(built, <int>{7});
    });
  });
}
