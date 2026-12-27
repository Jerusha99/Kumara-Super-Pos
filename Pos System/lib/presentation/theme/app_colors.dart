import 'package:flutter/material.dart';

/// Semantic colour tokens for the whole presentation layer.
///
/// Fresh emerald-green, mint, and crisp white design palette inspired by
/// modern supermarket POS interfaces. The four semantic colours (success /
/// warning / danger / info) convey meaning cleanly, while warm amber is used
/// sparingly for promotions and held-bill indicators.
///
/// Registered on [ThemeData.extensions] as a [ThemeExtension] so light and dark
/// mode share one set of names.
///
/// Usage:
/// ```dart
/// final colors = context.appColors;
/// Container(color: colors.surface, ...);
/// ```
class AppColors extends ThemeExtension<AppColors> {
  const AppColors({
    required this.brightness,
    required this.primary,
    required this.primaryHover,
    required this.primaryPressed,
    required this.onPrimary,
    required this.primarySoft,
    required this.onPrimarySoft,
    required this.accent,
    required this.accentSoft,
    required this.success,
    required this.successSoft,
    required this.warning,
    required this.warningSoft,
    required this.danger,
    required this.dangerSoft,
    required this.info,
    required this.infoSoft,
    required this.canvas,
    required this.surface,
    required this.surfaceMuted,
    required this.surfaceSunken,
    required this.border,
    required this.borderStrong,
    required this.textPrimary,
    required this.textSecondary,
    required this.textTertiary,
    required this.textDisabled,
    required this.textOnDark,
    required this.chartGrid,
    required this.chartAxisText,
    required this.chartComparison,
    required this.tableHeaderBg,
    required this.tableRowHover,
    required this.tableRowStripe,
    required this.tableBorder,
    required this.skeletonBase,
    required this.skeletonHighlight,
    required this.shadow,
    required this.shadowStrong,
    required this.overlayScrim,
  });

  final Brightness brightness;

  // --- Brand ---------------------------------------------------------------
  /// Brand green. Buttons, active navigation, the primary chart series.
  final Color primary;
  final Color primaryHover;
  final Color primaryPressed;
  final Color onPrimary;

  /// Tinted green for selected rows, chips and icon-chip backgrounds.
  final Color primarySoft;
  final Color onPrimarySoft;

  // --- The single accent ---------------------------------------------------
  /// Used for the comparison series and "informational" highlights.
  final Color accent;
  final Color accentSoft;

  // --- Semantic (meaning only) --------------------------------------------
  final Color success;
  final Color successSoft;
  final Color warning;
  final Color warningSoft;
  final Color danger;
  final Color dangerSoft;
  final Color info;
  final Color infoSoft;

  // --- Neutral surfaces ----------------------------------------------------
  /// Window background. Matches the value the existing theme already uses.
  final Color canvas;

  /// Card / panel background.
  final Color surface;

  /// Recessed blocks inside a card (legend wells, stat strips).
  final Color surfaceMuted;

  /// Table headers and wells.
  final Color surfaceSunken;

  final Color border;
  final Color borderStrong;

  // --- Text ----------------------------------------------------------------
  final Color textPrimary;
  final Color textSecondary;
  final Color textTertiary;
  final Color textDisabled;
  final Color textOnDark;

  // --- Charts --------------------------------------------------------------
  final Color chartGrid;
  final Color chartAxisText;

  /// Muted neutral for the previous-period comparison line.
  final Color chartComparison;

  // --- Tables --------------------------------------------------------------
  final Color tableHeaderBg;
  final Color tableRowHover;
  final Color tableRowStripe;
  final Color tableBorder;

  // --- Loading skeletons ---------------------------------------------------
  final Color skeletonBase;
  final Color skeletonHighlight;

  // --- Effects -------------------------------------------------------------
  final Color shadow;
  final Color shadowStrong;
  final Color overlayScrim;

  // -------------------------------------------------------------------------
  // Convenience
  // -------------------------------------------------------------------------

  bool get isDark => brightness == Brightness.dark;

  /// One soft shadow for every card in the app.
  List<BoxShadow> get cardShadow => [
        BoxShadow(
          color: shadow,
          blurRadius: isDark ? 0 : 14,
          offset: Offset(0, isDark ? 0 : 4),
        ),
      ];

  /// Slightly lifted — used on hover for clickable cards.
  List<BoxShadow> get cardShadowHover => [
        BoxShadow(
          color: shadowStrong,
          blurRadius: isDark ? 0 : 22,
          offset: Offset(0, isDark ? 0 : 8),
        ),
      ];

  /// A tinted background for a semantic badge / icon chip.
  Color softOf(Color semantic) => semantic.withValues(alpha: isDark ? 0.20 : 0.12);

  // -------------------------------------------------------------------------
  // Light
  // -------------------------------------------------------------------------

  static const AppColors light = AppColors(
    brightness: Brightness.light,
    primary: Color(0xFF0A9D3F),
    primaryHover: Color(0xFF088735),
    primaryPressed: Color(0xFF066E2B),
    onPrimary: Color(0xFFFFFFFF),
    primarySoft: Color(0xFFD9F2E2),
    onPrimarySoft: Color(0xFF087530),
    accent: Color(0xFFF5C942),
    accentSoft: Color(0xFFFFF4CC),
    success: Color(0xFF0A9D3F),
    successSoft: Color(0xFFE1F5E8),
    warning: Color(0xFFC98A00),
    warningSoft: Color(0xFFFFF5D6),
    danger: Color(0xFFD93838),
    dangerSoft: Color(0xFFFDECEC),
    info: Color(0xFF1F7A8C),
    infoSoft: Color(0xFFE6F4F6),
    canvas: Color(0xFFF4F6F5),
    surface: Color(0xFFFFFFFF),
    surfaceMuted: Color(0xFFF5F7F6),
    surfaceSunken: Color(0xFFEDF1EE),
    border: Color(0xFFE6EBE8),
    borderStrong: Color(0xFFD1DBD5),
    textPrimary: Color(0xFF19211E),
    textSecondary: Color(0xFF63706B),
    textTertiary: Color(0xFF939E99),
    textDisabled: Color(0xFFBAC3BF),
    textOnDark: Color(0xFFFFFFFF),
    chartGrid: Color(0xFFEAF0EC),
    chartAxisText: Color(0xFF7D8984),
    chartComparison: Color(0xFF9CA8A3),
    tableHeaderBg: Color(0xFFF1F5F2),
    tableRowHover: Color(0xFFF0FAF3),
    tableRowStripe: Color(0xFFFAFDFB),
    tableBorder: Color(0xFFE6EBE8),
    skeletonBase: Color(0xFFE8EEEC),
    skeletonHighlight: Color(0xFFF6F9F7),
    shadow: Color(0x0D0E2617),
    shadowStrong: Color(0x1A0E2617),
    overlayScrim: Color(0x66000000),
  );

  // -------------------------------------------------------------------------
  // Dark
  // -------------------------------------------------------------------------

  static const AppColors dark = AppColors(
    brightness: Brightness.dark,
    primary: Color(0xFF34C76A),
    primaryHover: Color(0xFF4CD47E),
    primaryPressed: Color(0xFF28AE59),
    onPrimary: Color(0xFF062110),
    primarySoft: Color(0xFF173823),
    onPrimarySoft: Color(0xFF8BE4A8),
    accent: Color(0xFFF2C94C),
    accentSoft: Color(0xFF3A3012),
    success: Color(0xFF3FD074),
    successSoft: Color(0xFF143521),
    warning: Color(0xFFF2BE4B),
    warningSoft: Color(0xFF36290E),
    danger: Color(0xFFF2726F),
    dangerSoft: Color(0xFF3A1615),
    info: Color(0xFF5FC0D1),
    infoSoft: Color(0xFF132D33),
    canvas: Color(0xFF0F1412),
    surface: Color(0xFF161D1A),
    surfaceMuted: Color(0xFF1E2723),
    surfaceSunken: Color(0xFF0D1210),
    border: Color(0xFF26322D),
    borderStrong: Color(0xFF34443D),
    textPrimary: Color(0xFFEEF4F0),
    textSecondary: Color(0xFFAAB7B1),
    textTertiary: Color(0xFF7E8E87),
    textDisabled: Color(0xFF55635D),
    textOnDark: Color(0xFFFFFFFF),
    chartGrid: Color(0xFF24302B),
    chartAxisText: Color(0xFF8C9B94),
    chartComparison: Color(0xFF72827B),
    tableHeaderBg: Color(0xFF1B2320),
    tableRowHover: Color(0xFF1F2B26),
    tableRowStripe: Color(0xFF131916),
    tableBorder: Color(0xFF26322D),
    skeletonBase: Color(0xFF1F2925),
    skeletonHighlight: Color(0xFF2B3832),
    shadow: Color(0x40000000),
    shadowStrong: Color(0x59000000),
    overlayScrim: Color(0x99000000),
  );

  // -------------------------------------------------------------------------
  // ThemeExtension
  // -------------------------------------------------------------------------

  @override
  AppColors copyWith({
    Brightness? brightness,
    Color? primary,
    Color? primaryHover,
    Color? primaryPressed,
    Color? onPrimary,
    Color? primarySoft,
    Color? onPrimarySoft,
    Color? accent,
    Color? accentSoft,
    Color? success,
    Color? successSoft,
    Color? warning,
    Color? warningSoft,
    Color? danger,
    Color? dangerSoft,
    Color? info,
    Color? infoSoft,
    Color? canvas,
    Color? surface,
    Color? surfaceMuted,
    Color? surfaceSunken,
    Color? border,
    Color? borderStrong,
    Color? textPrimary,
    Color? textSecondary,
    Color? textTertiary,
    Color? textDisabled,
    Color? textOnDark,
    Color? chartGrid,
    Color? chartAxisText,
    Color? chartComparison,
    Color? tableHeaderBg,
    Color? tableRowHover,
    Color? tableRowStripe,
    Color? tableBorder,
    Color? skeletonBase,
    Color? skeletonHighlight,
    Color? shadow,
    Color? shadowStrong,
    Color? overlayScrim,
  }) =>
      AppColors(
        brightness: brightness ?? this.brightness,
        primary: primary ?? this.primary,
        primaryHover: primaryHover ?? this.primaryHover,
        primaryPressed: primaryPressed ?? this.primaryPressed,
        onPrimary: onPrimary ?? this.onPrimary,
        primarySoft: primarySoft ?? this.primarySoft,
        onPrimarySoft: onPrimarySoft ?? this.onPrimarySoft,
        accent: accent ?? this.accent,
        accentSoft: accentSoft ?? this.accentSoft,
        success: success ?? this.success,
        successSoft: successSoft ?? this.successSoft,
        warning: warning ?? this.warning,
        warningSoft: warningSoft ?? this.warningSoft,
        danger: danger ?? this.danger,
        dangerSoft: dangerSoft ?? this.dangerSoft,
        info: info ?? this.info,
        infoSoft: infoSoft ?? this.infoSoft,
        canvas: canvas ?? this.canvas,
        surface: surface ?? this.surface,
        surfaceMuted: surfaceMuted ?? this.surfaceMuted,
        surfaceSunken: surfaceSunken ?? this.surfaceSunken,
        border: border ?? this.border,
        borderStrong: borderStrong ?? this.borderStrong,
        textPrimary: textPrimary ?? this.textPrimary,
        textSecondary: textSecondary ?? this.textSecondary,
        textTertiary: textTertiary ?? this.textTertiary,
        textDisabled: textDisabled ?? this.textDisabled,
        textOnDark: textOnDark ?? this.textOnDark,
        chartGrid: chartGrid ?? this.chartGrid,
        chartAxisText: chartAxisText ?? this.chartAxisText,
        chartComparison: chartComparison ?? this.chartComparison,
        tableHeaderBg: tableHeaderBg ?? this.tableHeaderBg,
        tableRowHover: tableRowHover ?? this.tableRowHover,
        tableRowStripe: tableRowStripe ?? this.tableRowStripe,
        tableBorder: tableBorder ?? this.tableBorder,
        skeletonBase: skeletonBase ?? this.skeletonBase,
        skeletonHighlight: skeletonHighlight ?? this.skeletonHighlight,
        shadow: shadow ?? this.shadow,
        shadowStrong: shadowStrong ?? this.shadowStrong,
        overlayScrim: overlayScrim ?? this.overlayScrim,
      );

  @override
  AppColors lerp(covariant AppColors? other, double t) {
    if (other == null) return this;
    Color c(Color a, Color b) => Color.lerp(a, b, t)!;
    return AppColors(
      brightness: t < 0.5 ? brightness : other.brightness,
      primary: c(primary, other.primary),
      primaryHover: c(primaryHover, other.primaryHover),
      primaryPressed: c(primaryPressed, other.primaryPressed),
      onPrimary: c(onPrimary, other.onPrimary),
      primarySoft: c(primarySoft, other.primarySoft),
      onPrimarySoft: c(onPrimarySoft, other.onPrimarySoft),
      accent: c(accent, other.accent),
      accentSoft: c(accentSoft, other.accentSoft),
      success: c(success, other.success),
      successSoft: c(successSoft, other.successSoft),
      warning: c(warning, other.warning),
      warningSoft: c(warningSoft, other.warningSoft),
      danger: c(danger, other.danger),
      dangerSoft: c(dangerSoft, other.dangerSoft),
      info: c(info, other.info),
      infoSoft: c(infoSoft, other.infoSoft),
      canvas: c(canvas, other.canvas),
      surface: c(surface, other.surface),
      surfaceMuted: c(surfaceMuted, other.surfaceMuted),
      surfaceSunken: c(surfaceSunken, other.surfaceSunken),
      border: c(border, other.border),
      borderStrong: c(borderStrong, other.borderStrong),
      textPrimary: c(textPrimary, other.textPrimary),
      textSecondary: c(textSecondary, other.textSecondary),
      textTertiary: c(textTertiary, other.textTertiary),
      textDisabled: c(textDisabled, other.textDisabled),
      textOnDark: c(textOnDark, other.textOnDark),
      chartGrid: c(chartGrid, other.chartGrid),
      chartAxisText: c(chartAxisText, other.chartAxisText),
      chartComparison: c(chartComparison, other.chartComparison),
      tableHeaderBg: c(tableHeaderBg, other.tableHeaderBg),
      tableRowHover: c(tableRowHover, other.tableRowHover),
      tableRowStripe: c(tableRowStripe, other.tableRowStripe),
      tableBorder: c(tableBorder, other.tableBorder),
      skeletonBase: c(skeletonBase, other.skeletonBase),
      skeletonHighlight: c(skeletonHighlight, other.skeletonHighlight),
      shadow: c(shadow, other.shadow),
      shadowStrong: c(shadowStrong, other.shadowStrong),
      overlayScrim: c(overlayScrim, other.overlayScrim),
    );
  }
}

/// Convenience accessors. Both fall back to the matching light/dark default so
/// a widget can never crash because a theme forgot to register the extension.
extension AppColorsX on BuildContext {
  AppColors get appColors {
    final theme = Theme.of(this);
    return theme.extension<AppColors>() ??
        (theme.brightness == Brightness.dark ? AppColors.dark : AppColors.light);
  }
}
