// The design language (docs/DESIGN.md) is kept in one place: colors, sizes,
// radii and fonts come from the design system. This test reads the sources of
// the app and of the packages and names every line that writes its own.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// A value that belongs in the design system, and the lines that may write it.
class _Rule {
  const _Rule(this.pattern, this.why, [this.allowed = const <String>[]]);

  final String pattern;
  final String why;

  /// 'end of the path' or 'end of the path: part of the line', with a reason
  /// beside each. An entry that matches nothing fails the test.
  final List<String> allowed;
}

const List<_Rule> _rules = <_Rule>[
  _Rule(r'Color\(0x|(?<!\w)Colors\.(?!transparent\b)', 'colors come from context.hds', <String>[
    // The window buttons look as each system draws them.
    'shell/window_frame.dart: static const Color',
    // The color a person gave a connection.
    'connections/connection_dialogs.dart: Color(0xFF000000 | v)',
    // Shadows, and white on the filled buttons.
    'design_system/lib/src/theme.dart: Colors.white',
    'design_system/lib/src/theme.dart: hadow',
  ]),
  _Rule(r'fontSize:\s*\d', 'sizes come from HdsType'),
  _Rule(r'letterSpacing:(?!\s*0\s*[,)])', 'text is not tracked'),
  _Rule(r'FontWeight\.(w[789]00|bold)', 'w600 is the strongest weight'),
  _Rule(r'fontFamily:', 'fonts come from HdsFonts', <String>['design_system/lib/src/theme.dart: HdsFonts.sansFamily']),
  _Rule(r'(?<!\w)Radius\.circular\(\d|BorderRadius\.circular\(\d', 'radii come from HdsRadius', <String>[
    // The bars of a run's timeline are thinner than the smallest radius.
    'pipelines/pipelines_page.dart: BorderRadius.circular(2)',
  ]),
  _Rule(r'\.toUpperCase\(\)', 'labels are in sentence case', <String>[
    // Names of keys and of file formats.
    'shell/commands.dart: keyLabel',
    'home/home_page.dart: d.format',
    // The first letter of a sentence, and a test for an abbreviation.
    'scheduler/schedule_draft.dart: text[0]',
    'app/relocation_controller.dart: t[0]',
    'modeler/model_inspector.dart: r[0]',
    'connections/connection_dialogs.dart: label[1] ==',
    // SQL keywords and type names, compared or written, not labels.
    'sql_editor/lib/src/formatter.dart',
    'sql_editor/lib/src/classify.dart',
    'sql_editor/lib/src/completion.dart',
    'data_grid/lib/src/data_grid.dart: dataType',
    'data_grid/lib/src/model.dart: dataType',
  ]),
  _Rule(r" · |'· | ·'|  ·", 'facts are separate, not joined with dots'),
];

/// Where the values themselves are defined.
const String _tokens = 'design_system/lib/src/tokens.dart';

void main() {
  final lines = <(String, int, String)>[];
  for (final root in <String>['lib', '../../packages/design_system/lib', '../../packages/data_grid/lib', '../../packages/sql_editor/lib']) {
    for (final f in Directory(root).listSync(recursive: true).whereType<File>()) {
      final path = f.path.replaceAll(r'\', '/');
      if (!path.endsWith('.dart') || path.startsWith('lib/src/rust/') || path.endsWith(_tokens)) {
        continue; // generated, or the tokens
      }
      final text = f.readAsLinesSync();
      for (var i = 0; i < text.length; i++) {
        if (!text[i].trimLeft().startsWith('//')) {
          lines.add((path, i + 1, text[i]));
        }
      }
    }
  }

  bool allows(String entry, String path, String line) {
    final at = entry.indexOf(': ');
    return at < 0 ? path.endsWith(entry) : path.endsWith(entry.substring(0, at)) && line.contains(entry.substring(at + 2));
  }

  test('the sources are found', () => expect(lines.length, greaterThan(20000)));

  test('the rules find what they name', () {
    bool found(String line) => _rules.any((_Rule r) => RegExp(r.pattern).hasMatch(line));
    for (final line in <String>[
      'color: const Color(0xFF112233),',
      'color: Colors.red,',
      'fontSize: 13,',
      'letterSpacing: 0.5,',
      'letterSpacing: 1.2)',
      'fontWeight: FontWeight.w700,',
      "fontFamily: 'Arial',",
      'borderRadius: BorderRadius.circular(5),',
      'Text(name.toUpperCase()),',
      r"'$a · $b'",
    ]) {
      expect(found(line), isTrue, reason: line);
    }
    for (final line in <String>['color: Colors.transparent,', 'letterSpacing: 0,', 'letterSpacing: 0)', 'fontWeight: FontWeight.w600,']) {
      expect(found(line), isFalse, reason: line);
    }
  });

  for (final rule in _rules) {
    test(rule.why, () {
      final pattern = RegExp(rule.pattern);
      final used = <String>{};
      final found = <String>[];
      for (final (path, number, line) in lines) {
        if (!pattern.hasMatch(line)) {
          continue;
        }
        final entries = rule.allowed.where((String e) => allows(e, path, line));
        entries.isEmpty ? found.add('$path:$number: ${line.trim()}') : used.addAll(entries);
      }
      expect(found, isEmpty, reason: rule.why);
      expect(rule.allowed.where((String e) => !used.contains(e)), isEmpty, reason: 'an exception that nothing needs any more');
    });
  }
}
