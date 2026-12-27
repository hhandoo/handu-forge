import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Words on a button that deletes or throws something away.
final RegExp _deletes = RegExp("confirm: '(Remove|Discard|Drop|Forget|Clear|Abort|Replace|Close)");

void main() {
  test('a confirmation that deletes or discards has the red button', () {
    final wrong = <String>[];
    var found = 0;
    for (final f in Directory('lib/src').listSync(recursive: true).whereType<File>()) {
      if (!f.path.endsWith('.dart')) {
        continue;
      }
      for (final call in f.readAsStringSync().split('confirmAction(').skip(1)) {
        // One argument a line, so the call ends at the first line that only closes it.
        final args = call.split(RegExp(r'\n\s*\);')).first;
        if (!_deletes.hasMatch(args)) {
          continue;
        }
        found++;
        if (!args.contains('destructive: true')) {
          wrong.add('${f.path}: ${_deletes.firstMatch(args)!.group(0)}');
        }
      }
    }
    // "Delete" is red without being told; see confirmAction.
    expect(found, greaterThan(15));
    expect(wrong, isEmpty);
  });
}
