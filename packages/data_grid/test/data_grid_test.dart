import 'package:data_grid/data_grid.dart';
import 'package:design_system/design_system.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('the column header grows with the text size', (WidgetTester tester) async {
    for (final scale in <double>[1, 1.3, 2]) {
      final source = PagedGridSource(
        columns: const <GridColumn>[GridColumn(name: 'amount', dataType: 'DECIMAL(18,2)')],
        rowCount: 100,
        loader: (int offset, int limit) async => GridPage(
          offset: offset,
          rows: <List<String?>>[
            for (var i = offset; i < offset + limit && i < 100; i++) <String?>['v$i'],
          ],
          totalRows: 100,
        ),
      );
      final key = GlobalKey<DataGridState>();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildHdsTheme(Brightness.light),
          home: Scaffold(
            body: MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(scale)),
              child: DataGrid(key: key, source: source),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'text at $scale');
      final name = tester.getRect(find.text('amount'));
      final type = tester.getRect(find.text('DECIMAL(18,2)'));
      final first = tester.getRect(find.text('v0'));
      expect(type.top, greaterThanOrEqualTo(name.bottom));
      expect(type.bottom, lessThanOrEqualTo(first.top), reason: 'the first row starts below the header');
      if (scale == 1) {
        expect(find.bySemanticsLabel('Data grid with 100 rows and 1 column'), findsOneWidget);
        expect(first.center.dy, 40 + HdsSize.rowHeight / 2, reason: 'nothing moves at the normal size');
      }
      await tester.pumpWidget(const SizedBox());
      source.dispose();
    }
  });
}
