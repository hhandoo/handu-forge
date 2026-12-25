import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Spacing scale (logical pixels).
///
/// handuLINK uses the same steps under other names. When a widget is ported
/// from there, translate the name, not the letters:
///
/// | here | px | handuLINK |
/// | --- | --- | --- |
/// | [xxs] | 2 | xxs |
/// | [xs] | 4 | xs |
/// | [sm] | 6 | none; only between an icon and its label |
/// | [md] | 8 | sm |
/// | [lg] | 12 | md |
/// | [xl] | 16 | lg |
/// | [xxl] | 24 | xl |
/// | [xxxl] | 32 | none |
abstract final class HdsSpace {
  static const double xxs = 2;
  static const double xs = 4;
  static const double sm = 6;
  static const double md = 8;
  static const double lg = 12;
  static const double xl = 16;
  static const double xxl = 24;
  static const double xxxl = 32;
}

/// Fixed component dimensions shared across the application.
abstract final class HdsSize {
  /// Grid rows: 13 px mono is an 18 px line.
  static const double rowHeight = 28;
  static const double headerHeight = 32;

  /// 30 px controls with 5 px above and below.
  static const double toolbarHeight = 40;
  // 1 px border plus clickable items of 24 px (WCAG 2.2 target size).
  static const double statusBarHeight = 26;
  static const double titleBarHeight = 44;
  static const double controlHeight = 30;
  static const double navWidthCollapsed = 56;
  static const double navWidthExpanded = 232;
  static const double navTileHeight = 30;

  /// Icon-only buttons, square.
  static const double iconButton = 28;

  /// Icons in rows, tabs and beside small text.
  static const double iconSm = 14;

  /// Icons in buttons and toolbars.
  static const double iconMd = 16;

  /// Icons beside a page title.
  static const double iconLg = 18;

  /// The icon of an empty state.
  static const double iconEmpty = 22;
  static const double radius = HdsRadius.sm;

  /// Dialog widths.
  static const double dialogSm = 420;
  static const double dialogMd = 440;
  static const double dialogLg = 520;
  static const double toastMaxWidth = 420;

  /// Width of every focus ring.
  static const double focusWidth = 2;
}

/// Corner radii. Chips and small marks use [sm]; controls, menus and cards
/// [md]; tiles [lg]; dialogs [xl]. Nothing is a pill.
abstract final class HdsRadius {
  static const double sm = 4;
  static const double md = 6;
  static const double lg = 8;
  static const double xl = 10;
}

/// Type scale (logical pixels). Three weights: 400, 500 and 600.
///
/// The theme maps Material's text styles onto it, with one exception:
/// `textTheme.bodyLarge` is [body], not [bodyLarge], because Material draws
/// what is typed into a field with it.
abstract final class HdsType {
  /// Chips, badges and key hints only.
  static const double chip = 11;

  /// Labels, captions and second lines. The same as [small].
  static const double caption = 12;
  static const double small = 12;

  /// Data cells and code snippets, in the code font. The one size that
  /// handuLINK's scale does not have: 14 is too wide for a grid.
  static const double data = 13;
  static const double body = 14;

  /// Section titles, w600.
  static const double title = 14;

  /// Emphasis: dialog titles, a lead line.
  static const double bodyLarge = 16;

  /// Page titles.
  static const double headline = 18;
  static const double display = 24;
}

/// Bundled font families (SIL Open Font License; see `fonts/`). They ship
/// inside the application: nothing is downloaded at runtime.
abstract final class HdsFonts {
  /// Interface text.
  static const String sans = 'IBM Plex Sans';

  /// Code, SQL and data cells.
  static const String mono = 'IBM Plex Mono';

  /// The package that declares the fonts.
  static const String package = 'design_system';

  /// The families as Flutter resolves them. Styles use these instead of
  /// `package:`, because Flutter puts the package's name before every fallback
  /// family too, and a system font never has that name.
  static const String sansFamily = 'packages/$package/$sans';
  static const String monoFamily = 'packages/$package/$mono';

  /// System fonts (Windows, macOS, Linux) for characters Plex does not have:
  /// parts of Greek, Cyrillic and Vietnamese, CJK, symbols such as ⌘, emoji.
  static const List<String> sansFallback = <String>['Segoe UI', '.AppleSystemUIFont', 'Noto Sans', 'DejaVu Sans', 'Noto Color Emoji'];
  static const List<String> monoFallback = <String>[
    'Cascadia Mono',
    'Consolas',
    'Menlo',
    'Noto Sans Mono',
    'DejaVu Sans Mono',
    'Noto Color Emoji',
  ];

  /// A style in the interface font. Unset values are inherited.
  static TextStyle sansStyle({double? size, FontWeight? weight, Color? color, double? height}) => TextStyle(
    fontFamily: sansFamily,
    fontFamilyFallback: sansFallback,
    fontSize: size,
    fontWeight: weight,
    color: color,
    height: height,
    letterSpacing: 0,
  );

  /// A style in the code font. Unset values are inherited.
  static TextStyle monoStyle({double? size, FontWeight? weight, Color? color, double? height}) => TextStyle(
    fontFamily: monoFamily,
    fontFamilyFallback: monoFallback,
    fontSize: size,
    fontWeight: weight,
    color: color,
    height: height,
    letterSpacing: 0,
  );

  /// Registers the fonts' licence with Flutter's licence page.
  static void registerLicenses() {
    LicenseRegistry.addLicense(() async* {
      final text = await rootBundle.loadString('packages/$package/fonts/IBMPlex-OFL.txt');
      yield LicenseEntryWithLineBreaks(const <String>[sans, mono], text);
    });
  }
}

/// Motion durations and curves. Motion only answers the user. Every implicit
/// animation passes its duration through [HdsMotion.of], so
/// animations are skipped when the platform asks for reduced motion.
abstract final class HdsMotion {
  static const Duration fast = Duration(milliseconds: 120);

  /// The sidebar opening and closing.
  static const Duration sidebar = Duration(milliseconds: 160);
  static const Duration medium = Duration(milliseconds: 200);
  static const Duration slow = Duration(milliseconds: 320);
  static const Curve standard = Curves.easeOutCubic;

  /// [duration], or zero when animations are disabled (reduced motion).
  static Duration of(BuildContext context, Duration duration) =>
      (MediaQuery.maybeDisableAnimationsOf(context) ?? false) ? Duration.zero : duration;
}

/// Shadows for surfaces that float above the workbench.
abstract final class HdsElevation {
  /// Dialogs.
  static List<BoxShadow> get dialog => <BoxShadow>[
    BoxShadow(color: Colors.black.withValues(alpha: 0.35), blurRadius: 32, offset: const Offset(0, 12)),
  ];

  /// Menus, toasts and the command palette.
  static List<BoxShadow> overlay(Brightness brightness) => <BoxShadow>[
    BoxShadow(color: Colors.black.withValues(alpha: 0.25), blurRadius: 16, offset: const Offset(0, 6)),
  ];

  /// Cards and panels: none. A hairline separates them from the page.
  static List<BoxShadow> raised(Brightness brightness) => const <BoxShadow>[];
}

/// The colours of the workbench: graphite surfaces and one gold, in
/// handuLINK's shades. This is the only colour type; widgets read it with
/// `context.hds`. Contrast of the pairs in use is checked by
/// `test/contrast_test.dart`; the rules are in `docs/DESIGN.md`.
@immutable
class HdsColors extends ThemeExtension<HdsColors> {
  const HdsColors({
    required this.canvas,
    required this.panel,
    required this.panelAlt,
    required this.popover,
    required this.border,
    required this.borderInput,
    required this.borderStrong,
    required this.text,
    required this.textMuted,
    required this.textSubtle,
    required this.accent,
    required this.accentSoft,
    required this.accentFill,
    required this.onAccentFill,
    required this.focusRing,
    required this.selection,
    required this.textSelection,
    required this.hover,
    required this.success,
    required this.warning,
    required this.danger,
    required this.dangerFill,
    required this.info,
    required this.nullValue,
    required this.gridStripe,
    required this.gridHeader,
    required this.chrome,
    required this.chromeBorder,
    required this.chromeText,
    required this.chromeMuted,
    required this.chromeHover,
    required this.chromeSelection,
    required this.splash,
    required this.scrim,
    required this.sqlKeyword,
    required this.sqlString,
    required this.sqlNumber,
    required this.sqlComment,
    required this.sqlFunction,
  });

  /// The page behind panels.
  final Color canvas;

  /// Panels, editors, grids and cards.
  final Color panel;

  /// Side panels and headers. The same shade as [panel]: hairlines separate
  /// them, not a second grey.
  final Color panelAlt;

  /// What floats above the page: dialogs, menus, toasts and tooltips.
  final Color popover;

  /// Hairlines between surfaces.
  final Color border;

  /// The edge of outline buttons, chips and the rule under a grid header.
  /// Below 3:1 on purpose: the label identifies those controls, not the edge.
  final Color borderInput;

  /// The outline of a field, checkbox or switch, at least 3:1 on the page,
  /// a panel, a popover and a selected row. Not on [hover].
  final Color borderStrong;

  /// Text, the theme's `onSurface`.
  final Color text;

  /// Quiet text: labels, captions, second lines.
  final Color textMuted;

  /// Hints and placeholders. There is one quiet level, so this equals
  /// [textMuted].
  final Color textSubtle;

  /// Gold that can be read: text, icons and 2 px markers. For a filled shape
  /// use [accentFill]. In the light theme it is 4.47:1 on [hover], so hovered
  /// text uses [text].
  final Color accent;

  /// A gold tint for badges and drop targets. Selected rows use [selection].
  final Color accentSoft;

  /// The gold of a filled shape with [onAccentFill] on it: the primary
  /// button, a switch that is on. Never text or a thin line: it is only 2.2
  /// to 2.7:1 on the light surfaces.
  final Color accentFill;

  /// Text and icons on [accentFill] (6.9:1).
  final Color onAccentFill;

  /// The ring around what has the keyboard focus.
  final Color focusRing;

  /// Selected rows and items: a neutral fill, with a gold marker beside it.
  final Color selection;

  /// Selected text. Neutral, because a gold tint makes SQL colours
  /// unreadable.
  final Color textSelection;

  /// Hovered rows and items.
  final Color hover;

  /// Success, healthy, connected.
  final Color success;

  /// Warnings and offline state.
  final Color warning;

  /// Errors, and destructive actions as text or an icon.
  final Color danger;

  /// The fill of a destructive button; its text is white (4.8:1).
  final Color dangerFill;

  /// Neutral information.
  final Color info;

  /// NULL values in grids.
  final Color nullValue;

  /// Alternate grid rows.
  final Color gridStripe;

  /// Grid and table column headers.
  final Color gridHeader;

  /// Title bar, navigation and status bar.
  final Color chrome;

  /// Borders on the chrome.
  final Color chromeBorder;

  /// Text on the chrome.
  final Color chromeText;

  /// Quiet text and icons on the chrome.
  final Color chromeMuted;

  /// Hovered items on the chrome, and pressable rows.
  final Color chromeHover;

  /// The selected item on the chrome.
  final Color chromeSelection;

  /// Behind the start screen, in both themes.
  final Color splash;

  /// Over the page while a dialog is open.
  final Color scrim;

  final Color sqlKeyword;
  final Color sqlString;
  final Color sqlNumber;
  final Color sqlComment;
  final Color sqlFunction;

  static const HdsColors dark = HdsColors(
    canvas: Color(0xFF121214),
    panel: Color(0xFF17171A),
    panelAlt: Color(0xFF17171A),
    popover: Color(0xFF1C1C20),
    border: Color(0xFF2C2C32),
    borderInput: Color(0xFF33333A),
    borderStrong: Color(0xFF6B6B74),
    text: Color(0xFFECECEE),
    textMuted: Color(0xFF9A9AA3),
    textSubtle: Color(0xFF9A9AA3),
    accent: Color(0xFFE0B354),
    accentSoft: Color(0xFF2C261C),
    accentFill: Color(0xFFC9962B),
    onAccentFill: Color(0xFF1A1405),
    focusRing: Color(0xFFE2B85E),
    selection: Color(0xFF212126),
    textSelection: Color(0xFF34343C),
    hover: Color(0xFF26262B),
    success: Color(0xFF4CC38A),
    warning: Color(0xFFF0A92E),
    danger: Color(0xFFFF6369),
    dangerFill: Color(0xFFD92D20),
    info: Color(0xFF70B8FF),
    nullValue: Color(0xFF9A9AA3),
    gridStripe: Color(0xFF19191D),
    gridHeader: Color(0xFF1C1C20),
    chrome: Color(0xFF17171A),
    chromeBorder: Color(0xFF2C2C32),
    chromeText: Color(0xFFECECEE),
    chromeMuted: Color(0xFF9A9AA3),
    chromeHover: Color(0xFF1C1C20),
    chromeSelection: Color(0xFF212126),
    splash: Color(0xFF0C0C0E),
    scrim: Color(0x99000000),
    sqlKeyword: Color(0xFFCF8E6D),
    sqlString: Color(0xFF6AAB73),
    sqlNumber: Color(0xFF2AACB8),
    sqlComment: Color(0xFF8C9094),
    sqlFunction: Color(0xFF56A8F5),
  );

  static const HdsColors light = HdsColors(
    canvas: Color(0xFFF7F7F8),
    panel: Color(0xFFFFFFFF),
    panelAlt: Color(0xFFFFFFFF),
    popover: Color(0xFFFFFFFF),
    border: Color(0xFFDEDEE2),
    borderInput: Color(0xFFD4D4D9),
    borderStrong: Color(0xFF85858D),
    text: Color(0xFF18181B),
    textMuted: Color(0xFF5F5F68),
    textSubtle: Color(0xFF5F5F68),
    accent: Color(0xFF8A6412),
    accentSoft: Color(0xFFF9F2E6),
    accentFill: Color(0xFFC9962B),
    onAccentFill: Color(0xFF1A1405),
    focusRing: Color(0xFF291D05),
    selection: Color(0xFFEFEFF1),
    textSelection: Color(0xFFD6D6DC),
    hover: Color(0xFFEAEAED),
    success: Color(0xFF146C44),
    warning: Color(0xFF8F5300),
    danger: Color(0xFFB42318),
    dangerFill: Color(0xFFD92D20),
    info: Color(0xFF1D5FC2),
    nullValue: Color(0xFF5F5F68),
    gridStripe: Color(0xFFFAFAFB),
    gridHeader: Color(0xFFF3F3F5),
    chrome: Color(0xFFFFFFFF),
    chromeBorder: Color(0xFFDEDEE2),
    chromeText: Color(0xFF18181B),
    chromeMuted: Color(0xFF5F5F68),
    chromeHover: Color(0xFFF4F4F6),
    chromeSelection: Color(0xFFEFEFF1),
    splash: Color(0xFF0C0C0E),
    scrim: Color(0x66000000),
    sqlKeyword: Color(0xFF0033B3),
    sqlString: Color(0xFF0A6B1A),
    sqlNumber: Color(0xFF1750EB),
    sqlComment: Color(0xFF66666C),
    sqlFunction: Color(0xFF00627A),
  );

  @override
  HdsColors copyWith({
    Color? canvas,
    Color? panel,
    Color? panelAlt,
    Color? popover,
    Color? border,
    Color? borderInput,
    Color? borderStrong,
    Color? text,
    Color? textMuted,
    Color? textSubtle,
    Color? accent,
    Color? accentSoft,
    Color? accentFill,
    Color? onAccentFill,
    Color? focusRing,
    Color? selection,
    Color? textSelection,
    Color? hover,
    Color? success,
    Color? warning,
    Color? danger,
    Color? dangerFill,
    Color? info,
    Color? nullValue,
    Color? gridStripe,
    Color? gridHeader,
    Color? chrome,
    Color? chromeBorder,
    Color? chromeText,
    Color? chromeMuted,
    Color? chromeHover,
    Color? chromeSelection,
    Color? splash,
    Color? scrim,
    Color? sqlKeyword,
    Color? sqlString,
    Color? sqlNumber,
    Color? sqlComment,
    Color? sqlFunction,
  }) => HdsColors(
    canvas: canvas ?? this.canvas,
    panel: panel ?? this.panel,
    panelAlt: panelAlt ?? this.panelAlt,
    popover: popover ?? this.popover,
    border: border ?? this.border,
    borderInput: borderInput ?? this.borderInput,
    borderStrong: borderStrong ?? this.borderStrong,
    text: text ?? this.text,
    textMuted: textMuted ?? this.textMuted,
    textSubtle: textSubtle ?? this.textSubtle,
    accent: accent ?? this.accent,
    accentSoft: accentSoft ?? this.accentSoft,
    accentFill: accentFill ?? this.accentFill,
    onAccentFill: onAccentFill ?? this.onAccentFill,
    focusRing: focusRing ?? this.focusRing,
    selection: selection ?? this.selection,
    textSelection: textSelection ?? this.textSelection,
    hover: hover ?? this.hover,
    success: success ?? this.success,
    warning: warning ?? this.warning,
    danger: danger ?? this.danger,
    dangerFill: dangerFill ?? this.dangerFill,
    info: info ?? this.info,
    nullValue: nullValue ?? this.nullValue,
    gridStripe: gridStripe ?? this.gridStripe,
    gridHeader: gridHeader ?? this.gridHeader,
    chrome: chrome ?? this.chrome,
    chromeBorder: chromeBorder ?? this.chromeBorder,
    chromeText: chromeText ?? this.chromeText,
    chromeMuted: chromeMuted ?? this.chromeMuted,
    chromeHover: chromeHover ?? this.chromeHover,
    chromeSelection: chromeSelection ?? this.chromeSelection,
    splash: splash ?? this.splash,
    scrim: scrim ?? this.scrim,
    sqlKeyword: sqlKeyword ?? this.sqlKeyword,
    sqlString: sqlString ?? this.sqlString,
    sqlNumber: sqlNumber ?? this.sqlNumber,
    sqlComment: sqlComment ?? this.sqlComment,
    sqlFunction: sqlFunction ?? this.sqlFunction,
  );

  /// Interpolates every colour, so theme changes animate smoothly.
  @override
  HdsColors lerp(HdsColors? other, double t) {
    if (other == null) {
      return this;
    }
    Color mix(Color a, Color b) => Color.lerp(a, b, t)!;
    return HdsColors(
      canvas: mix(canvas, other.canvas),
      panel: mix(panel, other.panel),
      panelAlt: mix(panelAlt, other.panelAlt),
      popover: mix(popover, other.popover),
      border: mix(border, other.border),
      borderInput: mix(borderInput, other.borderInput),
      borderStrong: mix(borderStrong, other.borderStrong),
      text: mix(text, other.text),
      textMuted: mix(textMuted, other.textMuted),
      textSubtle: mix(textSubtle, other.textSubtle),
      accent: mix(accent, other.accent),
      accentSoft: mix(accentSoft, other.accentSoft),
      accentFill: mix(accentFill, other.accentFill),
      onAccentFill: mix(onAccentFill, other.onAccentFill),
      focusRing: mix(focusRing, other.focusRing),
      selection: mix(selection, other.selection),
      textSelection: mix(textSelection, other.textSelection),
      hover: mix(hover, other.hover),
      success: mix(success, other.success),
      warning: mix(warning, other.warning),
      danger: mix(danger, other.danger),
      dangerFill: mix(dangerFill, other.dangerFill),
      info: mix(info, other.info),
      nullValue: mix(nullValue, other.nullValue),
      gridStripe: mix(gridStripe, other.gridStripe),
      gridHeader: mix(gridHeader, other.gridHeader),
      chrome: mix(chrome, other.chrome),
      chromeBorder: mix(chromeBorder, other.chromeBorder),
      chromeText: mix(chromeText, other.chromeText),
      chromeMuted: mix(chromeMuted, other.chromeMuted),
      chromeHover: mix(chromeHover, other.chromeHover),
      chromeSelection: mix(chromeSelection, other.chromeSelection),
      splash: mix(splash, other.splash),
      scrim: mix(scrim, other.scrim),
      sqlKeyword: mix(sqlKeyword, other.sqlKeyword),
      sqlString: mix(sqlString, other.sqlString),
      sqlNumber: mix(sqlNumber, other.sqlNumber),
      sqlComment: mix(sqlComment, other.sqlComment),
      sqlFunction: mix(sqlFunction, other.sqlFunction),
    );
  }

  List<Color> get _all => <Color>[
    canvas,
    panel,
    panelAlt,
    popover,
    border,
    borderInput,
    borderStrong,
    text,
    textMuted,
    textSubtle,
    accent,
    accentSoft,
    accentFill,
    onAccentFill,
    focusRing,
    selection,
    textSelection,
    hover,
    success,
    warning,
    danger,
    dangerFill,
    info,
    nullValue,
    gridStripe,
    gridHeader,
    chrome,
    chromeBorder,
    chromeText,
    chromeMuted,
    chromeHover,
    chromeSelection,
    splash,
    scrim,
    sqlKeyword,
    sqlString,
    sqlNumber,
    sqlComment,
    sqlFunction,
  ];

  @override
  bool operator ==(Object other) => identical(this, other) || other is HdsColors && listEquals(_all, other._all);

  @override
  int get hashCode => Object.hashAll(_all);
}

extension HdsThemeContext on BuildContext {
  HdsColors get hds => Theme.of(this).extension<HdsColors>() ?? HdsColors.dark;
  TextTheme get text => Theme.of(this).textTheme;

  /// Data cells and code snippets: 13 px mono, an 18 px line.
  TextStyle get mono => Theme.of(this).textTheme.bodySmall!.merge(HdsFonts.monoStyle(size: HdsType.data, height: 1.35));
}
