import 'package:flutter_test/flutter_test.dart';
import 'package:handu_forge/src/app/scope.dart';
import 'package:handu_forge/src/shell/shell.dart';

/// Waits until the engine is open and the workbench is there. Settling alone
/// does not: nothing moves on the screen while the engine opens.
Future<AppScope> opened(WidgetTester tester) async {
  final limit = DateTime.now().add(const Duration(minutes: 1));
  while (find.byType(Shell).evaluate().isEmpty) {
    if (DateTime.now().isAfter(limit)) {
      fail('The workbench did not open within a minute.');
    }
    await tester.pump(const Duration(milliseconds: 50));
  }
  await tester.pumpAndSettle();
  return AppScope.of(tester.element(find.byType(Shell)));
}
