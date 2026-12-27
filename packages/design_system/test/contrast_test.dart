// WCAG 2.2 contrast of every colour pair in use, in both themes. Text needs
// 4.5:1 (success criterion 1.4.3); a focus ring, the outline of a field and
// other marks need 3:1 (1.4.11). The rules are in docs/DESIGN.md.
//
// `accentFill` as a shape is only 2.2 to 2.7:1 on the light surfaces. It
// therefore always carries `onAccentFill` or a thumb position, and is never
// text; that is a rule for reviews, not something a colour test can check.
import 'dart:math' as math;

import 'package:design_system/design_system.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

double _luminance(Color c) {
  double channel(double v) => v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * channel(c.r) + 0.7152 * channel(c.g) + 0.0722 * channel(c.b);
}

double contrast(Color a, Color b) {
  final la = _luminance(a);
  final lb = _luminance(b);
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

/// Pairs under their limit that were looked at and accepted, each with the
/// ratio it must keep. An entry that reaches the limit fails the test, so the
/// list cannot go stale.
const Map<String, double> _accepted = <String, double>{
  // Hovered text buttons use `text`; gold icons need 3:1 only.
  'light accent on hover': 4.4,
  // No field, checkbox or switch is drawn on a hovered surface.
  'dark borderStrong on hover': 2.8,
  // While selected. A fainter selection could not be seen (docs/DESIGN.md).
  'dark sqlComment on textSelection': 3.8,
  'light sqlComment on textSelection': 3.9,
  'light sqlNumber on textSelection': 4.2,
};

void main() {
  test('the contrast formula matches WCAG reference values', () {
    expect(contrast(const Color(0xFF000000), const Color(0xFFFFFFFF)), closeTo(21, 0.01));
    expect(contrast(const Color(0xFF777777), const Color(0xFFFFFFFF)), closeTo(4.48, 0.01));
  });

  final seen = <String>{};

  for (final (name, c) in <(String, HdsColors)>[('dark', HdsColors.dark), ('light', HdsColors.light)]) {
    void check(Map<String, Color> marks, Map<String, Color> surfaces, double limit) {
      final failures = <String>[];
      for (final m in marks.entries) {
        for (final s in surfaces.entries) {
          final pair = '$name ${m.key} on ${s.key}';
          final ratio = contrast(m.value, s.value);
          final accepted = _accepted[pair];
          if (accepted != null) {
            seen.add(pair);
            if (ratio >= limit) {
              failures.add('$pair reaches $limit now: take it off the list');
            }
          }
          if (ratio < (accepted ?? limit)) {
            failures.add('$pair: ${ratio.toStringAsFixed(2)}');
          }
        }
      }
      expect(failures, isEmpty);
    }

    group('$name theme', () {
      final surfaces = <String, Color>{
        'canvas': c.canvas,
        'panel': c.panel,
        'panelAlt': c.panelAlt,
        'popover': c.popover,
        'gridHeader': c.gridHeader,
        'gridStripe': c.gridStripe,
        'selection': c.selection,
        'hover': c.hover,
      };
      final sql = <String, Color>{
        'sqlKeyword': c.sqlKeyword,
        'sqlString': c.sqlString,
        'sqlNumber': c.sqlNumber,
        'sqlComment': c.sqlComment,
        'sqlFunction': c.sqlFunction,
      };

      test('every text colour reaches 4.5:1 on every surface', () {
        check(
          <String, Color>{
            'text': c.text,
            'textMuted': c.textMuted,
            'textSubtle': c.textSubtle,
            'accent': c.accent,
            'success': c.success,
            'warning': c.warning,
            'danger': c.danger,
            'info': c.info,
            'nullValue': c.nullValue,
          },
          surfaces,
          4.5,
        );
        check(sql, surfaces, 4.5);
      });

      test('the focus ring and the outline of a field reach 3:1 on every surface', () {
        check(<String, Color>{'focusRing': c.focusRing, 'borderStrong': c.borderStrong}, surfaces, 3);
      });

      test('chrome text reaches 4.5:1 on the chrome, its hover and its selection', () {
        check(
          <String, Color>{'chromeText': c.chromeText, 'chromeMuted': c.chromeMuted, 'accent': c.accent},
          <String, Color>{'chrome': c.chrome, 'chromeHover': c.chromeHover, 'chromeSelection': c.chromeSelection},
          4.5,
        );
      });

      test('selected text stays readable', () {
        check(<String, Color>{'text': c.text, ...sql}, <String, Color>{'textSelection': c.textSelection}, 4.5);
      });

      test('text on a fill reaches 4.5:1', () {
        check(<String, Color>{'onAccentFill': c.onAccentFill}, <String, Color>{'accentFill': c.accentFill}, 4.5);
        check(<String, Color>{'white': Colors.white}, <String, Color>{'dangerFill': c.dangerFill}, 4.5);
        check(<String, Color>{'accent': c.accent}, <String, Color>{'accentSoft': c.accentSoft}, 4.5);
      });

      test('a badge reaches 4.5:1 on its own tint', () {
        for (final tone in HdsTone.values) {
          check(<String, Color>{tone.name: tone.color(c)}, <String, Color>{'its tint': tone.tint(c)}, 4.5);
        }
      });
    });
  }

  test('every accepted exception was met', () => expect(seen, _accepted.keys.toSet()));
}
