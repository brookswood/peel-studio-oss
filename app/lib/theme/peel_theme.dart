import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Brand tokens and Material 3 theme for Peel Studio.
///
/// Accessibility invariants:
/// - Peel Gold (#F5B800) is paired with Primary Ink (#111827, ~9.92:1) in
///   light mode and deep charcoal (#0F1117, ~10.5:1) in dark mode — both well
///   above WCAG 2.1 AAA (7:1) contrast.
/// - Interactive touch targets on compact/iOS layouts are >= 44x44 logical px.
abstract final class PeelColors {
  static const Color studioBackdrop = Color(0xFFF6F7F9);
  static const Color studioSurface = Color(0xFFFFFFFF);
  static const Color primaryInk = Color(0xFF111827);
  static const Color secondaryInk = Color(0xFF4B5563);
  static const Color mutedSlate = Color(0xFF6B7280);
  static const Color peelGold = Color(0xFFF5B800);
  static const Color peelGoldHover = Color(0xFFE0A700);
  static const Color studioIndigo = Color(0xFF4F46E5);
  static const Color studioIndigoSoft = Color(0xFFEEF2FF);
  static const Color success = Color(0xFF10B981);
  static const Color successDark = Color(0xFF047857);
  static const Color destructive = Color(0xFFB91C1C);
  static const Color destructiveAccent = Color(0xFFEF4444);
  static const Color destructiveSoft = Color(0xFFFEF2F2);
  static const Color border = Color(0xFFE5E7EB);
  static const Color borderStrong = Color(0xFFD1D5DB);
  static const Color goldSoft = Color(0xFFFEF9E7);

  /// Curated studio swatch palette for layer fills, strokes, and text.
  static const List<Color> studioPalette = <Color>[
    Color(0xFF111827), // Primary Ink
    Color(0xFFFFFFFF), // Studio Surface
    Color(0xFFF5B800), // Peel Gold
    Color(0xFF4F46E5), // Studio Indigo
    Color(0xFF10B981), // Studio Emerald
    Color(0xFFEF4444), // Studio Coral Red
    Color(0xFFF97316), // Warm Tangerine
    Color(0xFF0EA5E9), // Sky Cyan
    Color(0xFFEC4899), // Creator Pink
    Color(0xFFF3F4F6), // Cool Mist
    Color(0xFF1F2937), // Charcoal
    Color(0xFF000000), // Pure Black
  ];
}

/// Adaptive light/dark semantic color tokens for Peel Studio chrome.
///
/// Artwork canvas paper, thumbnails, layer swatches, and PNG/SVG export bytes
/// remain theme-invariant and do not read from [PeelPalette].
@immutable
class PeelPalette extends ThemeExtension<PeelPalette> {
  const PeelPalette({
    required this.isDark,
    required this.studioBackdrop,
    required this.studioSurface,
    required this.studioElevated,
    required this.primaryInk,
    required this.secondaryInk,
    required this.mutedSlate,
    required this.peelGold,
    required this.onPeelGold,
    required this.peelGoldHover,
    required this.goldSoft,
    required this.studioIndigo,
    required this.studioIndigoSoft,
    required this.onStudioIndigo,
    required this.success,
    required this.successDark,
    required this.destructive,
    required this.destructiveAccent,
    required this.destructiveSoft,
    required this.border,
    required this.borderStrong,
  });

  final bool isDark;
  final Color studioBackdrop;
  final Color studioSurface;
  final Color studioElevated;
  final Color primaryInk;
  final Color secondaryInk;
  final Color mutedSlate;
  final Color peelGold;
  final Color onPeelGold;
  final Color peelGoldHover;
  final Color goldSoft;
  final Color studioIndigo;
  final Color studioIndigoSoft;
  final Color onStudioIndigo;
  final Color success;
  final Color successDark;
  final Color destructive;
  final Color destructiveAccent;
  final Color destructiveSoft;
  final Color border;
  final Color borderStrong;

  static const PeelPalette light = PeelPalette(
    isDark: false,
    studioBackdrop: PeelColors.studioBackdrop,
    studioSurface: PeelColors.studioSurface,
    studioElevated: Color(0xFFF9FAFB),
    primaryInk: PeelColors.primaryInk,
    secondaryInk: PeelColors.secondaryInk,
    mutedSlate: PeelColors.mutedSlate,
    peelGold: PeelColors.peelGold,
    onPeelGold: PeelColors.primaryInk,
    peelGoldHover: PeelColors.peelGoldHover,
    goldSoft: PeelColors.goldSoft,
    studioIndigo: PeelColors.studioIndigo,
    studioIndigoSoft: PeelColors.studioIndigoSoft,
    onStudioIndigo: PeelColors.studioSurface,
    success: PeelColors.success,
    successDark: PeelColors.successDark,
    destructive: PeelColors.destructive,
    destructiveAccent: PeelColors.destructiveAccent,
    destructiveSoft: PeelColors.destructiveSoft,
    border: PeelColors.border,
    borderStrong: PeelColors.borderStrong,
  );

  static const PeelPalette dark = PeelPalette(
    isDark: true,
    studioBackdrop: Color(0xFF0F1117),
    studioSurface: Color(0xFF181C24),
    studioElevated: Color(0xFF222834),
    primaryInk: Color(0xFFF3F4F6),
    secondaryInk: Color(0xFFCBD5E1),
    mutedSlate: Color(0xFF94A3B8),
    peelGold: PeelColors.peelGold,
    onPeelGold: Color(0xFF0F1117),
    peelGoldHover: PeelColors.peelGoldHover,
    goldSoft: Color(0xFF2B2410),
    studioIndigo: Color(0xFF818CF8),
    studioIndigoSoft: Color(0xFF1E2240),
    onStudioIndigo: Color(0xFF0F1117),
    success: Color(0xFF34D399),
    successDark: Color(0xFF6EE7B7),
    destructive: Color(0xFFF87171),
    destructiveAccent: Color(0xFFFCA5A5),
    destructiveSoft: Color(0xFF2D161A),
    border: Color(0xFF2C3342),
    borderStrong: Color(0xFF3F485C),
  );

  @override
  PeelPalette copyWith({
    bool? isDark,
    Color? studioBackdrop,
    Color? studioSurface,
    Color? studioElevated,
    Color? primaryInk,
    Color? secondaryInk,
    Color? mutedSlate,
    Color? peelGold,
    Color? onPeelGold,
    Color? peelGoldHover,
    Color? goldSoft,
    Color? studioIndigo,
    Color? studioIndigoSoft,
    Color? onStudioIndigo,
    Color? success,
    Color? successDark,
    Color? destructive,
    Color? destructiveAccent,
    Color? destructiveSoft,
    Color? border,
    Color? borderStrong,
  }) {
    return PeelPalette(
      isDark: isDark ?? this.isDark,
      studioBackdrop: studioBackdrop ?? this.studioBackdrop,
      studioSurface: studioSurface ?? this.studioSurface,
      studioElevated: studioElevated ?? this.studioElevated,
      primaryInk: primaryInk ?? this.primaryInk,
      secondaryInk: secondaryInk ?? this.secondaryInk,
      mutedSlate: mutedSlate ?? this.mutedSlate,
      peelGold: peelGold ?? this.peelGold,
      onPeelGold: onPeelGold ?? this.onPeelGold,
      peelGoldHover: peelGoldHover ?? this.peelGoldHover,
      goldSoft: goldSoft ?? this.goldSoft,
      studioIndigo: studioIndigo ?? this.studioIndigo,
      studioIndigoSoft: studioIndigoSoft ?? this.studioIndigoSoft,
      onStudioIndigo: onStudioIndigo ?? this.onStudioIndigo,
      success: success ?? this.success,
      successDark: successDark ?? this.successDark,
      destructive: destructive ?? this.destructive,
      destructiveAccent: destructiveAccent ?? this.destructiveAccent,
      destructiveSoft: destructiveSoft ?? this.destructiveSoft,
      border: border ?? this.border,
      borderStrong: borderStrong ?? this.borderStrong,
    );
  }

  @override
  PeelPalette lerp(covariant ThemeExtension<PeelPalette>? other, double t) {
    if (other is! PeelPalette) {
      return this;
    }
    return PeelPalette(
      isDark: t < 0.5 ? isDark : other.isDark,
      studioBackdrop:
          Color.lerp(studioBackdrop, other.studioBackdrop, t) ?? studioBackdrop,
      studioSurface:
          Color.lerp(studioSurface, other.studioSurface, t) ?? studioSurface,
      studioElevated:
          Color.lerp(studioElevated, other.studioElevated, t) ?? studioElevated,
      primaryInk: Color.lerp(primaryInk, other.primaryInk, t) ?? primaryInk,
      secondaryInk:
          Color.lerp(secondaryInk, other.secondaryInk, t) ?? secondaryInk,
      mutedSlate: Color.lerp(mutedSlate, other.mutedSlate, t) ?? mutedSlate,
      peelGold: Color.lerp(peelGold, other.peelGold, t) ?? peelGold,
      onPeelGold: Color.lerp(onPeelGold, other.onPeelGold, t) ?? onPeelGold,
      peelGoldHover:
          Color.lerp(peelGoldHover, other.peelGoldHover, t) ?? peelGoldHover,
      goldSoft: Color.lerp(goldSoft, other.goldSoft, t) ?? goldSoft,
      studioIndigo:
          Color.lerp(studioIndigo, other.studioIndigo, t) ?? studioIndigo,
      studioIndigoSoft:
          Color.lerp(studioIndigoSoft, other.studioIndigoSoft, t) ??
              studioIndigoSoft,
      onStudioIndigo:
          Color.lerp(onStudioIndigo, other.onStudioIndigo, t) ?? onStudioIndigo,
      success: Color.lerp(success, other.success, t) ?? success,
      successDark: Color.lerp(successDark, other.successDark, t) ?? successDark,
      destructive: Color.lerp(destructive, other.destructive, t) ?? destructive,
      destructiveAccent:
          Color.lerp(destructiveAccent, other.destructiveAccent, t) ??
              destructiveAccent,
      destructiveSoft:
          Color.lerp(destructiveSoft, other.destructiveSoft, t) ??
              destructiveSoft,
      border: Color.lerp(border, other.border, t) ?? border,
      borderStrong:
          Color.lerp(borderStrong, other.borderStrong, t) ?? borderStrong,
    );
  }
}

extension PeelThemeContext on BuildContext {
  PeelPalette get peel =>
      Theme.of(this).extension<PeelPalette>() ??
      (Theme.of(this).brightness == Brightness.dark
          ? PeelPalette.dark
          : PeelPalette.light);
}

/// Utility to convert a Flutter [Color] to a `#RRGGBB` hex string.
String colorToHex(Color color) {
  final int argb = color.toARGB32();
  final int rgb = argb & 0x00FFFFFF;
  return '#${rgb.toRadixString(16).padLeft(6, '0').toUpperCase()}';
}

/// Utility to parse a `#RRGGBB` or `#AARRGGBB` hex string into a [Color].
Color hexToColor(String hex, {Color fallback = PeelColors.primaryInk}) {
  final String cleaned = hex.trim().replaceFirst('#', '');
  if (cleaned.length == 6) {
    final int? parsed = int.tryParse('FF$cleaned', radix: 16);
    if (parsed != null) return Color(parsed);
  } else if (cleaned.length == 8) {
    final int? parsed = int.tryParse(cleaned, radix: 16);
    if (parsed != null) return Color(parsed);
  }
  return fallback;
}

abstract final class PeelTheme {
  static const double minTouchTarget = 44.0;
  static const double desktopBreakpoint = 900.0;

  static ThemeData light() {
    const PeelPalette palette = PeelPalette.light;
    const ColorScheme colorScheme = ColorScheme(
      brightness: Brightness.light,
      primary: PeelColors.peelGold,
      onPrimary: PeelColors.primaryInk,
      secondary: PeelColors.studioIndigo,
      onSecondary: PeelColors.studioSurface,
      error: PeelColors.destructive,
      onError: PeelColors.studioSurface,
      surface: PeelColors.studioSurface,
      onSurface: PeelColors.primaryInk,
      surfaceContainerHighest: PeelColors.studioBackdrop,
      onSurfaceVariant: PeelColors.secondaryInk,
      outline: PeelColors.border,
      outlineVariant: PeelColors.borderStrong,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      colorScheme: colorScheme,
      extensions: const <ThemeExtension<dynamic>>[palette],
      scaffoldBackgroundColor: palette.studioBackdrop,
      dividerColor: palette.border,
      appBarTheme: const AppBarTheme(
        backgroundColor: PeelColors.studioSurface,
        foregroundColor: PeelColors.primaryInk,
        elevation: 0,
        scrolledUnderElevation: 1,
        surfaceTintColor: Colors.transparent,
        systemOverlayStyle: SystemUiOverlayStyle.dark,
        titleTextStyle: TextStyle(
          color: PeelColors.primaryInk,
          fontSize: 17,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.2,
        ),
      ),
      cardTheme: CardThemeData(
        color: palette.studioSurface,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: palette.border),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: palette.studioSurface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: palette.studioSurface,
        surfaceTintColor: Colors.transparent,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: palette.peelGold,
          foregroundColor: palette.onPeelGold,
          disabledBackgroundColor: palette.border,
          disabledForegroundColor: palette.mutedSlate,
          minimumSize: const Size(minTouchTarget, 48),
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          textStyle: const TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w700,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: palette.primaryInk,
          side: BorderSide(color: palette.borderStrong),
          minimumSize: const Size(minTouchTarget, 46),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          textStyle: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: palette.studioIndigo,
          minimumSize: const Size(minTouchTarget, minTouchTarget),
          textStyle: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: palette.studioSurface,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: palette.mutedSlate),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: palette.mutedSlate),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(
            color: palette.studioIndigo,
            width: 2,
          ),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: palette.destructive),
        ),
        labelStyle: TextStyle(color: palette.secondaryInk),
        hintStyle: TextStyle(color: palette.mutedSlate),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          minimumSize: const Size(minTouchTarget, minTouchTarget),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: palette.primaryInk,
        contentTextStyle: TextStyle(
          color: palette.studioSurface,
          fontSize: 14,
          fontWeight: FontWeight.w500,
        ),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: palette.studioElevated,
        selectedColor: palette.studioIndigoSoft,
        side: BorderSide(color: palette.border),
        labelStyle: TextStyle(
          color: palette.primaryInk,
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
        ),
      ),
      tabBarTheme: TabBarThemeData(
        labelColor: palette.primaryInk,
        unselectedLabelColor: palette.secondaryInk,
        indicatorColor: palette.studioIndigo,
        dividerColor: palette.border,
      ),
    );
  }

  static ThemeData dark() {
    const PeelPalette palette = PeelPalette.dark;
    final ColorScheme colorScheme = ColorScheme(
      brightness: Brightness.dark,
      primary: palette.peelGold,
      onPrimary: palette.onPeelGold,
      secondary: palette.studioIndigo,
      onSecondary: palette.onStudioIndigo,
      error: palette.destructive,
      onError: palette.studioBackdrop,
      surface: palette.studioSurface,
      onSurface: palette.primaryInk,
      surfaceContainerHighest: palette.studioElevated,
      onSurfaceVariant: palette.secondaryInk,
      outline: palette.border,
      outlineVariant: palette.borderStrong,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: colorScheme,
      extensions: const <ThemeExtension<dynamic>>[palette],
      cupertinoOverrideTheme: const CupertinoThemeData(
        brightness: Brightness.dark,
        primaryColor: PeelColors.peelGold,
      ),
      scaffoldBackgroundColor: palette.studioBackdrop,
      dividerColor: palette.border,
      appBarTheme: AppBarTheme(
        backgroundColor: palette.studioSurface,
        foregroundColor: palette.primaryInk,
        elevation: 0,
        scrolledUnderElevation: 1,
        surfaceTintColor: Colors.transparent,
        systemOverlayStyle: SystemUiOverlayStyle.light,
        titleTextStyle: TextStyle(
          color: palette.primaryInk,
          fontSize: 17,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.2,
        ),
      ),
      cardTheme: CardThemeData(
        color: palette.studioSurface,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: palette.border),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: palette.studioSurface,
        surfaceTintColor: Colors.transparent,
        titleTextStyle: TextStyle(
          color: palette.primaryInk,
          fontSize: 18,
          fontWeight: FontWeight.w700,
        ),
        contentTextStyle: TextStyle(
          color: palette.secondaryInk,
          fontSize: 14,
          height: 1.45,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: palette.border),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: palette.studioSurface,
        surfaceTintColor: Colors.transparent,
        modalBackgroundColor: palette.studioSurface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: palette.peelGold,
          foregroundColor: palette.onPeelGold,
          disabledBackgroundColor: palette.studioElevated,
          disabledForegroundColor: palette.mutedSlate,
          minimumSize: const Size(minTouchTarget, 48),
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          textStyle: const TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w700,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: palette.primaryInk,
          side: BorderSide(color: palette.borderStrong),
          minimumSize: const Size(minTouchTarget, 46),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          textStyle: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: palette.studioIndigo,
          minimumSize: const Size(minTouchTarget, minTouchTarget),
          textStyle: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: palette.studioElevated,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: palette.borderStrong),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: palette.borderStrong),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(
            color: palette.studioIndigo,
            width: 2,
          ),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: palette.destructive),
        ),
        labelStyle: TextStyle(color: palette.secondaryInk),
        hintStyle: TextStyle(color: palette.mutedSlate),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          foregroundColor: palette.primaryInk,
          minimumSize: const Size(minTouchTarget, minTouchTarget),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: palette.studioElevated,
        contentTextStyle: TextStyle(
          color: palette.primaryInk,
          fontSize: 14,
          fontWeight: FontWeight.w500,
        ),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: palette.borderStrong),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: palette.studioElevated,
        selectedColor: palette.studioIndigoSoft,
        side: BorderSide(color: palette.border),
        labelStyle: TextStyle(
          color: palette.primaryInk,
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
        ),
      ),
      tabBarTheme: TabBarThemeData(
        labelColor: palette.primaryInk,
        unselectedLabelColor: palette.secondaryInk,
        indicatorColor: palette.studioIndigo,
        dividerColor: palette.border,
      ),
    );
  }
}
