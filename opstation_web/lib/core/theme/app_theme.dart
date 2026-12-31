import 'package:flutter/material.dart';

class AppTheme {
  static const primary = Color(0xFF2F6FED);
  static const primaryDark = Color(0xFF1B45A0);
  // ── Menu colours: the standard navy, or a person's own choice (Menu colours in the user menu) ──
  static Color? _menuBg, _menuTx, _menuIc;
  static void applyMenuColors({Color? bg, Color? text, Color? icon}) { _menuBg = bg; _menuTx = text; _menuIc = icon; }
  static Color get sidebar => _menuBg ?? const Color(0xFF111B33);
  static Color get sidebarPanel {
    final b = _menuBg;
    if (b == null) return const Color(0xFF0B1220);
    final h = HSLColor.fromColor(b);
    return h.withLightness(b.computeLuminance() > 0.5 ? (h.lightness - 0.06).clamp(0.0, 1.0) : h.lightness * 0.68).toColor();
  }
  static Color get sidebarText => _menuTx == null ? const Color(0xFF94A3B8) : _menuTx!.withOpacity(0.68);
  /// Strong menu text/icons (titles, the active item).
  static Color get menuInk => _menuTx ?? Colors.white;
  static Color get menuDim => _menuTx == null ? Colors.white70 : _menuTx!.withOpacity(0.74);
  static Color get menuFaint => _menuTx == null ? Colors.white54 : _menuTx!.withOpacity(0.56);
  static Color get menuLine => (_menuTx ?? Colors.white).withOpacity(0.12);
  static Color get menuHover => (_menuTx ?? Colors.white).withOpacity(0.10);
  /// Inactive menu icons: the person's icon colour if they chose one, else the text tones.
  static Color get menuIcon => _menuIc ?? sidebarText;
  static Color get menuIconDim => _menuIc ?? menuDim;
  static Color get menuIconFaint => _menuIc ?? menuFaint;
  static const sidebarActive = Color(0xFF2F6FED);
  static const background = Color(0xFFF8FAFC);
  static const card = Colors.white;
  static const border = Color(0xFFE2E8F0);
  static const textPrimary = Color(0xFF0F172A);
  static const textSecondary = Color(0xFF64748B);
  static const success = Color(0xFF10B981);
  static const danger = Color(0xFFEF4444);
  static const warning = Color(0xFFF59E0B);

  // ── Motion tokens (shared timing + curves for animations) ──────────────
  static const Duration motionFast = Duration(milliseconds: 120);
  static const Duration motionBase = Duration(milliseconds: 220);
  static const Duration motionSlow = Duration(milliseconds: 320);
  static const Curve motionCurve = Curves.easeOutCubic;
  static const Curve motionEmphasized = Cubic(0.2, 0.0, 0.0, 1.0);

  static ThemeData light() {
    return ThemeData(
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(seedColor: primary),
      scaffoldBackgroundColor: background,
      cardColor: card,
      fontFamily: 'Inter',
      inputDecorationTheme: InputDecorationTheme(
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: primary, width: 2),
        ),
        filled: true,
        fillColor: Colors.white,
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: primary,
          foregroundColor: Colors.white,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        ),
      ),
    );
  }
}

/// Responsive helpers on BuildContext. Available anywhere app_theme.dart is
/// imported. `isMobile` (< 700) drives the phone layouts; `isCompact` (< 500)
/// is the tighter small-phone breakpoint; `pagePadding` is the standard page
/// inset (smaller on phones).
extension ResponsiveContext on BuildContext {
  double get screenWidth => MediaQuery.of(this).size.width;
  bool get isMobile => screenWidth < 700;
  bool get isCompact => screenWidth < 500;
  EdgeInsets get pagePadding => EdgeInsets.all(isMobile ? 12 : 24);
}
