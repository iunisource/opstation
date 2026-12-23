import 'package:flutter/material.dart';

import '../../../core/theme/app_colors.dart';

/// Colours of the driver screens. One colour always means one thing:
/// blue = go, yellow = cash, green = done, red = not done, purple = pickup from a supplier,
/// black = photo and office note, grey = nothing to do.
///
/// The meaning colours are the same in light and dark. Only the background, the cards, the text
/// and the grey change: they follow the app's own dark palette. [dark] is set once per screen by
/// [DriverScope] (the screens read it while they build).
class DC {
  DC._();

  /// Set by [DriverScope] from the app theme. Read while building.
  static bool dark = false;

  /// For short-lived pages: reads the app theme (so the page rebuilds if it changes) and sets [dark].
  static void sync(BuildContext context) {
    dark = Theme.of(context).brightness == Brightness.dark;
  }

  // meaning colours: the same in light and dark
  static const blue = Color(0xFF1D4ED8); // go: start, map, current stop (white text)
  static const yellow = Color(0xFFFFC400); // cash to take / cash collected (dark text)
  static const green = Color(0xFF047857); // done (white text)
  static const red = Color(0xFFC81E1E); // not done, nothing else is red
  static const purple = Color(0xFF6D28D9); // pickup from a supplier (white text)

  /// Dark text that stays dark in dark mode too: for text and icons on yellow.
  static const dk = Color(0xFF0F172A);

  // these follow light / dark
  static Color get black => dark ? const Color(0xFF020617) : const Color(0xFF0F172A); // photo, office note (white text)
  static Color get grey => dark ? const Color(0xFF334155) : const Color(0xFFE2E8F0); // nothing to do
  static Color get bg => dark ? AppColors.scaffoldDark : const Color(0xFFEEF1F5);
  static Color get card => dark ? AppColors.surfaceDark : Colors.white;
  static Color get ink => dark ? AppColors.textPrimaryDark : const Color(0xFF0F172A); // text
  static Color get mute => dark ? AppColors.textSecondaryDark : const Color(0xFF475569); // secondary text
  static Color get line => dark ? AppColors.borderDark : const Color(0xFFCBD5E1);
}

/// Wrap a driver screen's content in this: it reads the app theme, tells [DC] whether it is dark
/// and rebuilds the content when the theme changes.
class DriverScope extends StatelessWidget {
  final Widget child;
  const DriverScope({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    DC.dark = dark;
    return KeyedSubtree(key: ValueKey(dark), child: child);
  }
}
