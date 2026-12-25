import 'package:design_system/design_system.dart';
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
}
