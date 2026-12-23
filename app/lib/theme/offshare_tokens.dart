import 'package:flutter/material.dart';

/// Three-layer design tokens mapped directly from d:/offshare/design-system/tokens.json.
class OffSharePrimitives {
  OffSharePrimitives._();

  static const Color slate50 = Color(0xFFF8FAFC);
  static const Color slate100 = Color(0xFFF1F5F9);
  static const Color slate200 = Color(0xFFE2E8F0);
  static const Color slate300 = Color(0xFFCBD5E1);
  static const Color slate400 = Color(0xFF94A3B8);
  static const Color slate500 = Color(0xFF64748B);
  static const Color slate700 = Color(0xFF334155);
  static const Color slate800 = Color(0xFF1E293B);
  static const Color slate900 = Color(0xFF0F172A);
  static const Color slate950 = Color(0xFF020617);

  static const Color cobalt400 = Color(0xFF60A5FA);
  static const Color cobalt500 = Color(0xFF3B82F6);
  static const Color cobalt600 = Color(0xFF2563EB);
  static const Color cobalt700 = Color(0xFF1D4ED8);
  static const Color cobalt50 = Color(0xFFEFF6FF);

  static const Color cyan500 = Color(0xFF06B6D4);
  static const Color cyan600 = Color(0xFF0891B2);

  static const Color emerald50 = Color(0xFFECFDF5);
  static const Color emerald500 = Color(0xFF10B981);
  static const Color emerald600 = Color(0xFF059669);
  static const Color emerald950 = Color(0xFF022C22);

  static const Color amber50 = Color(0xFFFFFBEB);
  static const Color amber500 = Color(0xFFF59E0B);
  static const Color amber950 = Color(0xFF451A03);

  static const Color red50 = Color(0xFFFEF2F2);
  static const Color red500 = Color(0xFFEF4444);
  static const Color red600 = Color(0xFFDC2626);
  static const Color red950 = Color(0xFF450A0A);

  static const Color white = Color(0xFFFFFFFF);
}

class OffShareTokens extends ThemeExtension<OffShareTokens> {
  const OffShareTokens({
    required this.background,
    required this.foreground,
    required this.card,
    required this.surfaceElevated,
    required this.primary,
    required this.primarySubtle,
    required this.accent,
    required this.success,
    required this.successSubtle,
    required this.warning,
    required this.warningSubtle,
    required this.destructive,
    required this.destructiveSubtle,
    required this.mutedForeground,
    required this.border,
    required this.qrSurface,
    required this.qrForeground,
  });

  final Color background;
  final Color foreground;
  final Color card;
  final Color surfaceElevated;
  final Color primary;
  final Color primarySubtle;
  final Color accent;
  final Color success;
  final Color successSubtle;
  final Color warning;
  final Color warningSubtle;
  final Color destructive;
  final Color destructiveSubtle;
  final Color mutedForeground;
  final Color border;
  final Color qrSurface;
  final Color qrForeground;

  static const light = OffShareTokens(
    background: OffSharePrimitives.slate50,
    foreground: OffSharePrimitives.slate900,
    card: OffSharePrimitives.white,
    surfaceElevated: OffSharePrimitives.slate100,
    primary: OffSharePrimitives.cobalt600,
    primarySubtle: OffSharePrimitives.cobalt50,
    accent: OffSharePrimitives.cyan600,
    success: OffSharePrimitives.emerald600,
    successSubtle: OffSharePrimitives.emerald50,
    warning: OffSharePrimitives.amber500,
    warningSubtle: OffSharePrimitives.amber50,
    destructive: OffSharePrimitives.red600,
    destructiveSubtle: OffSharePrimitives.red50,
    mutedForeground: OffSharePrimitives.slate500,
    border: OffSharePrimitives.slate200,
    qrSurface: OffSharePrimitives.white,
    qrForeground: OffSharePrimitives.slate950,
  );

  static const dark = OffShareTokens(
    background: OffSharePrimitives.slate950,
    foreground: OffSharePrimitives.slate50,
    card: OffSharePrimitives.slate900,
    surfaceElevated: OffSharePrimitives.slate800,
    primary: OffSharePrimitives.cobalt500,
    primarySubtle: OffSharePrimitives.slate800,
    accent: OffSharePrimitives.cyan500,
    success: OffSharePrimitives.emerald500,
    successSubtle: OffSharePrimitives.emerald950,
    warning: OffSharePrimitives.amber500,
    warningSubtle: OffSharePrimitives.amber950,
    destructive: OffSharePrimitives.red500,
    destructiveSubtle: OffSharePrimitives.red950,
    mutedForeground: OffSharePrimitives.slate400,
    border: OffSharePrimitives.slate800,
    qrSurface: OffSharePrimitives.white,
    qrForeground: OffSharePrimitives.slate950,
  );

  static ThemeData buildTheme(Brightness brightness) {
    final tokens = brightness == Brightness.dark ? dark : light;
    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      scaffoldBackgroundColor: tokens.background,
      colorScheme: ColorScheme(
        brightness: brightness,
        primary: tokens.primary,
        onPrimary: OffSharePrimitives.white,
        secondary: tokens.surfaceElevated,
        onSecondary: tokens.foreground,
        error: tokens.destructive,
        onError: OffSharePrimitives.white,
        surface: tokens.card,
        onSurface: tokens.foreground,
      ),
      extensions: [tokens],
    );
  }

  @override
  OffShareTokens copyWith({
    Color? background,
    Color? foreground,
    Color? card,
    Color? surfaceElevated,
    Color? primary,
    Color? primarySubtle,
    Color? accent,
    Color? success,
    Color? successSubtle,
    Color? warning,
    Color? warningSubtle,
    Color? destructive,
    Color? destructiveSubtle,
    Color? mutedForeground,
    Color? border,
    Color? qrSurface,
    Color? qrForeground,
  }) {
    return OffShareTokens(
      background: background ?? this.background,
      foreground: foreground ?? this.foreground,
      card: card ?? this.card,
      surfaceElevated: surfaceElevated ?? this.surfaceElevated,
      primary: primary ?? this.primary,
      primarySubtle: primarySubtle ?? this.primarySubtle,
      accent: accent ?? this.accent,
      success: success ?? this.success,
      successSubtle: successSubtle ?? this.successSubtle,
      warning: warning ?? this.warning,
      warningSubtle: warningSubtle ?? this.warningSubtle,
      destructive: destructive ?? this.destructive,
      destructiveSubtle: destructiveSubtle ?? this.destructiveSubtle,
      mutedForeground: mutedForeground ?? this.mutedForeground,
      border: border ?? this.border,
      qrSurface: qrSurface ?? this.qrSurface,
      qrForeground: qrForeground ?? this.qrForeground,
    );
  }

  @override
  OffShareTokens lerp(ThemeExtension<OffShareTokens>? other, double t) {
    if (other is! OffShareTokens) return this;
    return OffShareTokens(
      background: Color.lerp(background, other.background, t)!,
      foreground: Color.lerp(foreground, other.foreground, t)!,
      card: Color.lerp(card, other.card, t)!,
      surfaceElevated: Color.lerp(surfaceElevated, other.surfaceElevated, t)!,
      primary: Color.lerp(primary, other.primary, t)!,
      primarySubtle: Color.lerp(primarySubtle, other.primarySubtle, t)!,
      accent: Color.lerp(accent, other.accent, t)!,
      success: Color.lerp(success, other.success, t)!,
      successSubtle: Color.lerp(successSubtle, other.successSubtle, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
      warningSubtle: Color.lerp(warningSubtle, other.warningSubtle, t)!,
      destructive: Color.lerp(destructive, other.destructive, t)!,
      destructiveSubtle:
          Color.lerp(destructiveSubtle, other.destructiveSubtle, t)!,
      mutedForeground: Color.lerp(mutedForeground, other.mutedForeground, t)!,
      border: Color.lerp(border, other.border, t)!,
      qrSurface: Color.lerp(qrSurface, other.qrSurface, t)!,
      qrForeground: Color.lerp(qrForeground, other.qrForeground, t)!,
    );
  }
}
