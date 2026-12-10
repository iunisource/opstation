import 'dart:html' as html;
import 'package:flutter/material.dart';
import '../theme/app_theme.dart';

/// Text size for the ledger tables, remembered per signed-in user (in this browser):
/// each user picks their own and nobody else's screen changes.
class LedgerFont {
  static const steps = [0.9, 1.0, 1.15, 1.3, 1.5, 1.75];
  static String _key(String? userId) => 'ledger_font_scale_${userId ?? 'anon'}';

  static double load(String? userId) {
    try {
      final v = double.tryParse(html.window.localStorage[_key(userId)] ?? '');
      if (v != null && v >= steps.first && v <= steps.last) return v;
    } catch (_) {}
    return 1.0;
  }

  static void save(String? userId, double v) {
    try {
      if (v == 1.0) {
        html.window.localStorage.remove(_key(userId));
      } else {
        html.window.localStorage[_key(userId)] = v.toString();
      }
    } catch (_) {}
  }

  /// Draws [child] with its text scaled, so every figure in a ledger grows together.
  static Widget scaled(double scale, Widget child) {
    if (scale == 1.0) return child;
    return Builder(builder: (ctx) => MediaQuery(data: MediaQuery.of(ctx).copyWith(textScaler: TextScaler.linear(scale)), child: child));
  }
}

/// "A− 115% A+" — smaller / bigger text; tap the percentage to go back to normal.
class LedgerFontControl extends StatelessWidget {
  final double scale;
  final ValueChanged<double> onChanged;
  const LedgerFontControl({super.key, required this.scale, required this.onChanged});

  int get _i {
    var best = 0;
    for (var i = 0; i < LedgerFont.steps.length; i++) {
      if ((LedgerFont.steps[i] - scale).abs() < (LedgerFont.steps[best] - scale).abs()) best = i;
    }
    return best;
  }

  @override
  Widget build(BuildContext context) {
    final i = _i;
    Widget btn(String t, double size, bool on, VoidCallback f, String tip) => Tooltip(
          message: tip,
          child: InkWell(
            onTap: on ? f : null,
            borderRadius: BorderRadius.circular(6),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
              child: Text(t, style: TextStyle(fontSize: size, fontWeight: FontWeight.w800, color: on ? AppTheme.primary : Colors.black26)),
            ),
          ),
        );
    return Container(
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(6), border: Border.all(color: AppTheme.border)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        btn('A−', 12, i > 0, () => onChanged(LedgerFont.steps[i - 1]), 'Smaller text'),
        Tooltip(
          message: 'Text size — only for you. Tap to reset.',
          child: InkWell(
            onTap: scale == 1.0 ? null : () => onChanged(1.0),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Text('${(LedgerFont.steps[i] * 100).round()}%', style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
            ),
          ),
        ),
        btn('A+', 16, i < LedgerFont.steps.length - 1, () => onChanged(LedgerFont.steps[i + 1]), 'Larger text'),
      ]),
    );
  }
}
