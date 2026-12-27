import 'package:material_ui/material_ui.dart';

import 'tokens.dart';

/// The outline of a button: [rest], and a 2 px ring outside it while it has
/// the keyboard focus. On a gold [filled] button the ring is in the text
/// colour, because the ring's own gold would look like a bigger button.
WidgetStateProperty<BorderSide?> hdsSide(HdsColors c, {BorderSide? rest, bool filled = false}) =>
    WidgetStateProperty.resolveWith((Set<WidgetState> s) => s.contains(WidgetState.focused) ? _ring(filled ? c.text : c.focusRing) : rest);

BorderSide _ring(Color color) => BorderSide(color: color, width: HdsSize.focusWidth, strokeAlign: BorderSide.strokeAlignOutside);

/// Styles for buttons that the theme cannot tell apart by their type.
abstract final class HdsButtons {
  /// A filled button that deletes or discards something.
  static ButtonStyle destructive(BuildContext context) => _filled(context.hds, context.hds.dangerFill, Colors.white);

  static ButtonStyle _filled(HdsColors c, Color fill, Color ink) => ButtonStyle(
    backgroundColor: WidgetStateProperty.resolveWith((Set<WidgetState> s) => s.contains(WidgetState.disabled) ? c.selection : fill),
    foregroundColor: WidgetStateProperty.resolveWith((Set<WidgetState> s) => s.contains(WidgetState.disabled) ? c.textMuted : ink),
    iconColor: WidgetStateProperty.resolveWith((Set<WidgetState> s) => s.contains(WidgetState.disabled) ? c.textMuted : ink),
    overlayColor: WidgetStateProperty.resolveWith(
      (Set<WidgetState> s) => s.contains(WidgetState.pressed)
          ? ink.withValues(alpha: 0.14)
          : s.contains(WidgetState.hovered)
          ? ink.withValues(alpha: 0.08)
          : Colors.transparent,
    ),
  );
}

/// Builds the dense desktop theme for the given brightness.
///
/// Every Material component the app uses is mapped onto the design tokens:
/// 30 px controls with 6 px corners, hairline borders, the bundled IBM Plex
/// Sans typeface, one gold for the main action, and a 2 px focus ring.
/// Screens should rely on these themes rather than styling individual
/// widgets. The rules are in `docs/DESIGN.md`.
ThemeData buildHdsTheme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final c = dark ? HdsColors.dark : HdsColors.light;
  final scheme = ColorScheme(
    brightness: brightness,
    // The readable gold, so a Material widget without a theme here stays
    // legible. Filled shapes name accentFill themselves.
    primary: c.accent,
    onPrimary: dark ? c.onAccentFill : Colors.white,
    primaryContainer: c.accentSoft,
    onPrimaryContainer: c.accent,
    secondary: c.textMuted,
    onSecondary: c.panel,
    secondaryContainer: c.selection,
    onSecondaryContainer: c.text,
    error: c.danger,
    onError: dark ? c.canvas : Colors.white,
    surface: c.panel,
    onSurface: c.text,
    onSurfaceVariant: c.textMuted,
    surfaceContainerLowest: c.canvas,
    surfaceContainerLow: c.panelAlt,
    surfaceContainer: c.panel,
    surfaceContainerHigh: c.popover,
    surfaceContainerHighest: c.popover,
    surfaceTint: Colors.transparent,
    outline: c.borderStrong,
    outlineVariant: c.border,
    shadow: Colors.black,
    scrim: c.scrim,
    inverseSurface: c.popover,
    onInverseSurface: c.text,
  );

  final radius = BorderRadius.circular(HdsRadius.md);
  final shape = RoundedRectangleBorder(borderRadius: radius);
  final chipShape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(HdsRadius.sm));
  final popoverShape = RoundedRectangleBorder(
    borderRadius: radius,
    side: BorderSide(color: c.border),
  );
  final menuShadow = Colors.black.withValues(alpha: 0.25);
  const controlSize = Size(0, HdsSize.controlHeight);

  /// Hover and press fills of a button that has no fill of its own.
  final quietOverlay = WidgetStateProperty.resolveWith(
    (Set<WidgetState> s) => s.contains(WidgetState.pressed)
        ? c.selection
        : s.contains(WidgetState.hovered)
        ? c.hover
        : Colors.transparent,
  );
  WidgetStateProperty<Color?> unlessDisabled(Color color) => WidgetStateProperty.resolveWith(
    (Set<WidgetState> s) => s.contains(WidgetState.disabled) ? c.textMuted.withValues(alpha: 0.6) : color,
  );

  final label = HdsFonts.sansStyle(size: HdsType.body, weight: FontWeight.w500, height: 1.3);
  final body = HdsFonts.sansStyle(size: HdsType.body, color: c.text);
  final small = HdsFonts.sansStyle(size: HdsType.small, color: c.textMuted);

  final base = ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    brightness: brightness,
    fontFamily: HdsFonts.sansFamily,
    fontFamilyFallback: HdsFonts.sansFallback,
    visualDensity: VisualDensity.compact,
    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    splashFactory: NoSplash.splashFactory,
    highlightColor: Colors.transparent,
    hoverColor: c.hover,
    // Only for rows that are still a bare InkWell; HdsPressable draws a ring.
    focusColor: c.focusRing.withValues(alpha: 0.18),
    scaffoldBackgroundColor: c.canvas,
    // The menu of a DropdownButton has no theme of its own and uses this.
    canvasColor: c.popover,
    cardColor: c.panel,
    dividerColor: c.border,
    disabledColor: c.textSubtle,
    extensions: <ThemeExtension<dynamic>>[c],
  );

  final text = base.textTheme.apply(bodyColor: c.text, displayColor: c.text);
  TextStyle size(TextStyle? s, double px, FontWeight w, {double height = 1.4}) =>
      (s ?? const TextStyle()).copyWith(fontSize: px, fontWeight: w, height: height, letterSpacing: 0);

  OutlineInputBorder outline(Color color, [double width = 1]) => OutlineInputBorder(
    borderRadius: radius,
    borderSide: BorderSide(color: color, width: width),
  );
  final menuStyle = MenuStyle(
    backgroundColor: WidgetStatePropertyAll(c.popover),
    surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
    elevation: const WidgetStatePropertyAll(6),
    shadowColor: WidgetStatePropertyAll(menuShadow),
    side: WidgetStatePropertyAll(BorderSide(color: c.border)),
    shape: WidgetStatePropertyAll(shape),
    padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(vertical: 4)),
  );

  return base.copyWith(
    textTheme: text.copyWith(
      displaySmall: size(text.displaySmall, HdsType.display, FontWeight.w600, height: 1.3),
      headlineMedium: size(text.headlineMedium, HdsType.display, FontWeight.w600, height: 1.3),
      headlineSmall: size(text.headlineSmall, HdsType.display, FontWeight.w600, height: 1.3),
      titleLarge: size(text.titleLarge, HdsType.headline, FontWeight.w600, height: 1.3),
      // DropdownButton draws its value and items with titleMedium, so it is
      // plain body text here. Section titles are titleSmall.
      titleMedium: size(text.titleMedium, HdsType.body, FontWeight.w400),
      titleSmall: size(text.titleSmall, HdsType.title, FontWeight.w600, height: 1.3),
      // TextField draws what is typed with bodyLarge.
      bodyLarge: size(text.bodyLarge, HdsType.body, FontWeight.w400),
      bodyMedium: size(text.bodyMedium, HdsType.body, FontWeight.w400),
      bodySmall: size(text.bodySmall, HdsType.small, FontWeight.w400),
      labelLarge: size(text.labelLarge, HdsType.body, FontWeight.w500, height: 1.3),
      labelMedium: size(text.labelMedium, HdsType.small, FontWeight.w500, height: 1.3),
      labelSmall: size(text.labelSmall, HdsType.caption, FontWeight.w600, height: 1.3),
    ),
    iconTheme: IconThemeData(size: HdsSize.iconMd, color: c.textMuted),
    dividerTheme: DividerThemeData(color: c.border, thickness: 1, space: 1),
    textSelectionTheme: TextSelectionThemeData(selectionColor: c.textSelection, cursorColor: c.accent, selectionHandleColor: c.accent),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 450),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      textStyle: HdsFonts.sansStyle(size: HdsType.small, color: c.text, height: 1.3),
      decoration: BoxDecoration(
        color: c.popover,
        borderRadius: radius,
        border: Border.all(color: c.border),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      filled: true,
      fillColor: c.panel,
      hoverColor: Colors.transparent,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
      floatingLabelBehavior: FloatingLabelBehavior.always,
      labelStyle: small.copyWith(fontWeight: FontWeight.w500),
      floatingLabelStyle: small.copyWith(fontWeight: FontWeight.w500),
      hintStyle: body.copyWith(color: c.textMuted),
      helperStyle: small,
      errorStyle: small.copyWith(color: c.danger),
      prefixIconColor: c.textMuted,
      suffixIconColor: c.textMuted,
      border: outline(c.borderStrong),
      enabledBorder: outline(c.borderStrong),
      disabledBorder: outline(c.border),
      focusedBorder: outline(c.focusRing, HdsSize.focusWidth),
      errorBorder: outline(c.danger),
      focusedErrorBorder: outline(c.danger, HdsSize.focusWidth),
    ),
    dropdownMenuTheme: DropdownMenuThemeData(textStyle: body, menuStyle: menuStyle),
    filledButtonTheme: FilledButtonThemeData(
      // Standard density keeps the configured height: the theme's compact
      // density would take 8 px off, below the 24 px WCAG target size.
      style: HdsButtons._filled(c, c.accentFill, c.onAccentFill).copyWith(
        visualDensity: VisualDensity.standard,
        minimumSize: const WidgetStatePropertyAll(controlSize),
        padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12)),
        shape: WidgetStatePropertyAll(shape),
        side: hdsSide(c, filled: true),
        elevation: const WidgetStatePropertyAll(0),
        iconSize: const WidgetStatePropertyAll(HdsSize.iconMd),
        textStyle: WidgetStatePropertyAll(label),
      ),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ButtonStyle(
        visualDensity: VisualDensity.standard,
        minimumSize: const WidgetStatePropertyAll(controlSize),
        shape: WidgetStatePropertyAll(shape),
        side: hdsSide(c, rest: BorderSide(color: c.borderInput)),
        elevation: const WidgetStatePropertyAll(0),
        backgroundColor: WidgetStatePropertyAll(c.panel),
        foregroundColor: unlessDisabled(c.text),
        overlayColor: quietOverlay,
        textStyle: WidgetStatePropertyAll(label),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: ButtonStyle(
        visualDensity: VisualDensity.standard,
        minimumSize: const WidgetStatePropertyAll(controlSize),
        padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12)),
        shape: WidgetStatePropertyAll(shape),
        side: hdsSide(c, rest: BorderSide(color: c.borderInput)),
        foregroundColor: unlessDisabled(c.text),
        iconColor: unlessDisabled(c.textMuted),
        overlayColor: quietOverlay,
        iconSize: const WidgetStatePropertyAll(HdsSize.iconMd),
        textStyle: WidgetStatePropertyAll(label),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      // Neutral, not gold: a quiet action must not compete with the main one.
      style: ButtonStyle(
        visualDensity: VisualDensity.standard,
        minimumSize: const WidgetStatePropertyAll(Size(0, HdsSize.iconButton)),
        padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 10)),
        shape: WidgetStatePropertyAll(shape),
        side: hdsSide(c),
        foregroundColor: unlessDisabled(c.text),
        iconColor: unlessDisabled(c.textMuted),
        overlayColor: quietOverlay,
        iconSize: const WidgetStatePropertyAll(HdsSize.iconMd),
        textStyle: WidgetStatePropertyAll(label),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll(Size.square(HdsSize.iconButton)),
        padding: const WidgetStatePropertyAll(EdgeInsets.all(4)),
        iconSize: const WidgetStatePropertyAll(HdsSize.iconMd),
        shape: WidgetStatePropertyAll(shape),
        side: hdsSide(c),
        overlayColor: quietOverlay,
        backgroundColor: WidgetStateProperty.resolveWith(
          (Set<WidgetState> s) => s.contains(WidgetState.selected) ? c.selection : Colors.transparent,
        ),
        foregroundColor: WidgetStateProperty.resolveWith(
          (Set<WidgetState> s) => s.contains(WidgetState.disabled)
              ? c.textMuted.withValues(alpha: 0.6)
              : s.contains(WidgetState.selected)
              ? c.accent
              : c.textMuted,
        ),
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        visualDensity: const VisualDensity(horizontal: -2, vertical: -3),
        minimumSize: const WidgetStatePropertyAll(Size(0, HdsSize.iconButton)),
        padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12)),
        shape: WidgetStatePropertyAll(shape),
        side: hdsSide(c, rest: BorderSide(color: c.borderInput)),
        textStyle: WidgetStatePropertyAll(label),
        overlayColor: quietOverlay,
        backgroundColor: WidgetStateProperty.resolveWith(
          (Set<WidgetState> s) => s.contains(WidgetState.selected) ? c.selection : Colors.transparent,
        ),
        foregroundColor: WidgetStateProperty.resolveWith((Set<WidgetState> s) => s.contains(WidgetState.selected) ? c.text : c.textMuted),
        iconColor: WidgetStateProperty.resolveWith((Set<WidgetState> s) => s.contains(WidgetState.selected) ? c.accent : c.textMuted),
      ),
      selectedIcon: const Icon(Icons.check, size: HdsSize.iconSm),
    ),
    switchTheme: SwitchThemeData(
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      overlayColor: const WidgetStatePropertyAll(Colors.transparent),
      thumbColor: WidgetStateProperty.resolveWith(
        (Set<WidgetState> s) => s.contains(WidgetState.selected) && !s.contains(WidgetState.disabled) ? c.onAccentFill : c.borderStrong,
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (Set<WidgetState> s) => s.contains(WidgetState.selected) && !s.contains(WidgetState.disabled) ? c.accentFill : c.panel,
      ),
      trackOutlineColor: WidgetStateProperty.resolveWith(
        (Set<WidgetState> s) => s.contains(WidgetState.disabled)
            ? c.borderInput
            : s.contains(WidgetState.focused)
            ? c.focusRing
            : s.contains(WidgetState.selected)
            // The fill alone is under 3:1 on the light panel.
            ? c.accent
            : c.borderStrong,
      ),
      trackOutlineWidth: WidgetStateProperty.resolveWith((Set<WidgetState> s) => s.contains(WidgetState.focused) ? 3 : 1.5),
      thumbIcon: const WidgetStatePropertyAll(Icon(null)),
    ),
    checkboxTheme: CheckboxThemeData(
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.compact,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(HdsRadius.sm)),
      overlayColor: const WidgetStatePropertyAll(Colors.transparent),
      fillColor: WidgetStateProperty.resolveWith(
        (Set<WidgetState> s) => !s.contains(WidgetState.selected)
            ? Colors.transparent
            : s.contains(WidgetState.disabled)
            ? c.selection
            : c.accentFill,
      ),
      checkColor: WidgetStateProperty.resolveWith((Set<WidgetState> s) => s.contains(WidgetState.disabled) ? c.textMuted : c.onAccentFill),
      side: WidgetStateBorderSide.resolveWith(
        (Set<WidgetState> s) => s.contains(WidgetState.disabled)
            ? BorderSide(color: c.borderInput, width: 1.5)
            : s.contains(WidgetState.error)
            ? BorderSide(color: c.danger, width: 1.5)
            : s.contains(WidgetState.focused)
            ? _ring(c.focusRing)
            : s.contains(WidgetState.selected)
            ? BorderSide(color: c.accent)
            : BorderSide(color: c.borderStrong, width: 1.5),
      ),
    ),
    radioTheme: RadioThemeData(
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.compact,
      overlayColor: WidgetStateProperty.resolveWith(
        (Set<WidgetState> s) => s.contains(WidgetState.focused) ? c.focusRing.withValues(alpha: 0.3) : Colors.transparent,
      ),
      // Ring and dot are one thin mark, so they use the readable gold.
      fillColor: WidgetStateProperty.resolveWith(
        (Set<WidgetState> s) => s.contains(WidgetState.disabled)
            ? c.borderInput
            : s.contains(WidgetState.selected)
            ? c.accent
            : c.borderStrong,
      ),
    ),
    sliderTheme: SliderThemeData(
      activeTrackColor: c.accentFill,
      thumbColor: c.accent,
      inactiveTrackColor: c.borderStrong,
      overlayColor: c.focusRing.withValues(alpha: 0.2),
      trackHeight: 3,
    ),
    chipTheme: ChipThemeData(
      backgroundColor: Colors.transparent,
      selectedColor: c.selection,
      side: BorderSide(color: c.borderInput),
      shape: chipShape,
      labelStyle: HdsFonts.sansStyle(size: HdsType.chip, weight: FontWeight.w500, color: c.text),
      iconTheme: IconThemeData(size: HdsSize.iconSm, color: c.accent),
      checkmarkColor: c.accent,
      // A chip is 32 px less its density. The tick and the remove button are
      // as high as what the vertical padding leaves of that, so 8 makes them
      // 16 px, like the label, and not the whole chip.
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
      labelPadding: const EdgeInsets.symmetric(horizontal: 4),
      deleteIconBoxConstraints: const BoxConstraints.tightFor(width: 24, height: 16),
    ),
    listTileTheme: ListTileThemeData(
      dense: true,
      visualDensity: VisualDensity.compact,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12),
      minVerticalPadding: 4,
      horizontalTitleGap: 10,
      iconColor: c.textMuted,
      selectedColor: c.text,
      selectedTileColor: c.selection,
      shape: shape,
      titleTextStyle: body,
      subtitleTextStyle: small,
    ),
    tabBarTheme: TabBarThemeData(
      labelColor: c.text,
      unselectedLabelColor: c.textMuted,
      indicatorColor: c.accent,
      dividerColor: c.border,
      labelStyle: label,
      unselectedLabelStyle: label,
      indicatorSize: TabBarIndicatorSize.label,
      overlayColor: WidgetStateProperty.resolveWith(
        (Set<WidgetState> s) => s.contains(WidgetState.focused)
            ? c.focusRing.withValues(alpha: 0.24)
            : s.contains(WidgetState.hovered)
            ? c.hover
            : Colors.transparent,
      ),
    ),
    cardTheme: CardThemeData(
      color: c.panel,
      elevation: 0,
      margin: EdgeInsets.zero,
      surfaceTintColor: Colors.transparent,
      shape: popoverShape,
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: c.popover,
      surfaceTintColor: Colors.transparent,
      barrierColor: c.scrim,
      elevation: 0,
      shadowColor: Colors.black,
      titleTextStyle: HdsFonts.sansStyle(size: HdsType.bodyLarge, weight: FontWeight.w600, color: c.text, height: 1.3),
      contentTextStyle: HdsFonts.sansStyle(size: HdsType.body, color: c.text, height: 1.4),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(HdsRadius.xl),
        side: BorderSide(color: c.border),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: c.popover,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      shadowColor: menuShadow,
      menuPadding: const EdgeInsets.symmetric(vertical: 4),
      // Material 3 reads this one, not textStyle.
      labelTextStyle: WidgetStateProperty.resolveWith(
        (Set<WidgetState> s) => body.copyWith(fontWeight: FontWeight.w400, color: unlessDisabled(c.text).resolve(s)),
      ),
      shape: popoverShape,
    ),
    menuTheme: MenuThemeData(style: menuStyle),
    menuButtonTheme: MenuButtonThemeData(
      style: ButtonStyle(
        visualDensity: VisualDensity.standard,
        minimumSize: const WidgetStatePropertyAll(Size(180, HdsSize.controlHeight)),
        padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12)),
        textStyle: WidgetStatePropertyAll(HdsFonts.sansStyle(size: HdsType.body)),
        shape: WidgetStatePropertyAll(shape),
      ),
    ),
    scrollbarTheme: ScrollbarThemeData(
      thickness: const WidgetStatePropertyAll(8),
      radius: const Radius.circular(HdsRadius.sm),
      thumbColor: WidgetStateProperty.resolveWith(
        (Set<WidgetState> s) =>
            s.contains(WidgetState.hovered) || s.contains(WidgetState.dragged) ? c.borderStrong : c.borderStrong.withValues(alpha: 0.5),
      ),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: c.accentFill,
      linearTrackColor: c.selection,
      circularTrackColor: Colors.transparent,
    ),
    badgeTheme: BadgeThemeData(
      backgroundColor: c.accentFill,
      textColor: c.onAccentFill,
      textStyle: HdsFonts.sansStyle(size: HdsType.chip, weight: FontWeight.w600),
    ),
    navigationBarTheme: NavigationBarThemeData(backgroundColor: c.panel, indicatorColor: c.selection, surfaceTintColor: Colors.transparent),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      width: HdsSize.toastMaxWidth,
      elevation: 6,
      backgroundColor: c.popover,
      contentTextStyle: body,
      actionTextColor: c.accent,
      closeIconColor: c.textMuted,
      shape: popoverShape,
    ),
  );
}
