import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show FontFeature;
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../format/time_format.dart';
import '../theme/app_theme.dart';

/// Home-screen clock: a small analog face (smooth second hand) beside the digital
/// time and date. Follows the organization's 12/24-hour setting.
class HomeClock extends StatefulWidget {
  const HomeClock({super.key});
  @override
  State<HomeClock> createState() => _HomeClockState();
}

class _HomeClockState extends State<HomeClock> {
  Timer? _t;
  DateTime _now = DateTime.now();

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  // Wake up right at the start of each second.
  void _schedule() {
    final n = DateTime.now();
    _t = Timer(Duration(milliseconds: 1000 - n.millisecond + 5), () {
      if (!mounted) return;
      setState(() => _now = DateTime.now());
      _schedule();
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final w = MediaQuery.of(context).size.width;
    final phone = w < 700;
    const ink = Color(0xFF0F172A);
    final use24 = OrgTimeFormat.use24;
    final hm = DateFormat(use24 ? 'HH:mm' : 'hh:mm').format(_now);
    final ss = DateFormat('ss').format(_now);
    final ampm = use24 ? '' : DateFormat('a').format(_now);
    final date = DateFormat(phone ? 'EEE, d MMM y' : 'EEEE, d MMMM y').format(_now);
    final face = phone ? 54.0 : 68.0;
    return Container(
      padding: EdgeInsets.fromLTRB(phone ? 8 : 12, phone ? 8 : 10, phone ? 12 : 18, phone ? 8 : 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppTheme.border),
        boxShadow: const [BoxShadow(color: Color(0x140F172A), blurRadius: 18, offset: Offset(0, 6))],
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        SizedBox(
          width: face, height: face,
          child: CustomPaint(painter: _AnalogPainter(_now, AppTheme.primary)),
        ),
        SizedBox(width: phone ? 10 : 14),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(hm, style: TextStyle(
                    fontSize: phone ? 23 : 30, height: 1.1, fontWeight: FontWeight.w800, color: ink, letterSpacing: -0.8,
                    fontFeatures: const [FontFeature.tabularFigures()])),
                const SizedBox(width: 4),
                Text(':$ss', style: TextStyle(
                    fontSize: phone ? 12 : 14, fontWeight: FontWeight.w600, color: const Color(0xFF94A3B8),
                    fontFeatures: const [FontFeature.tabularFigures()])),
                if (ampm.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                    decoration: BoxDecoration(color: AppTheme.primary.withOpacity(0.10), borderRadius: BorderRadius.circular(6)),
                    child: Text(ampm, style: TextStyle(
                        fontSize: phone ? 10 : 11, fontWeight: FontWeight.w800, color: AppTheme.primary, letterSpacing: 0.4)),
                  ),
                ],
              ],
            ),
            if (w >= 320) ...[
              const SizedBox(height: 3),
              Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.calendar_today_outlined, size: phone ? 11 : 12, color: const Color(0xFF475569)),
                const SizedBox(width: 5),
                Text(date, style: TextStyle(fontSize: phone ? 11 : 12.5, fontWeight: FontWeight.w600, color: const Color(0xFF334155))),
              ]),
            ],
          ],
        ),
      ]),
    );
  }
}

class _AnalogPainter extends CustomPainter {
  final DateTime t;
  final Color accent;
  _AnalogPainter(this.t, this.accent);

  static const _ink = Color(0xFF0F172A);

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.shortestSide / 2;

    // face
    canvas.drawCircle(c, r, Paint()..color = const Color(0xFFF8FAFC));
    canvas.drawCircle(c, r - 0.75, Paint()
      ..style = PaintingStyle.stroke..strokeWidth = 1.5..color = const Color(0xFFCBD5E1));

    // tick marks
    for (var i = 0; i < 12; i++) {
      final a = i * math.pi / 6;
      final major = i % 3 == 0;
      final len = major ? r * 0.16 : r * 0.09;
      final outer = r * 0.90;
      final p1 = c + Offset(math.sin(a), -math.cos(a)) * outer;
      final p2 = c + Offset(math.sin(a), -math.cos(a)) * (outer - len);
      canvas.drawLine(p1, p2, Paint()
        ..strokeCap = StrokeCap.round
        ..strokeWidth = major ? r * 0.045 : r * 0.028
        ..color = major ? _ink : const Color(0xFF94A3B8));
    }

    Offset tip(double angle, double len) => c + Offset(math.sin(angle), -math.cos(angle)) * len;

    final sec = t.second + t.millisecond / 1000;
    final min = t.minute + sec / 60;
    final hr = (t.hour % 12) + min / 60;

    // hour + minute hands
    canvas.drawLine(c, tip(hr * math.pi / 6, r * 0.50),
        Paint()..strokeCap = StrokeCap.round..strokeWidth = r * 0.085..color = _ink);
    canvas.drawLine(c, tip(min * math.pi / 30, r * 0.74),
        Paint()..strokeCap = StrokeCap.round..strokeWidth = r * 0.055..color = _ink);

    // second hand with a short tail
    final sa = sec * math.pi / 30;
    canvas.drawLine(c - (tip(sa, r * 0.18) - c), tip(sa, r * 0.80),
        Paint()..strokeCap = StrokeCap.round..strokeWidth = r * 0.028..color = accent);

    // centre cap
    canvas.drawCircle(c, r * 0.08, Paint()..color = accent);
    canvas.drawCircle(c, r * 0.035, Paint()..color = Colors.white);
  }

  @override
  bool shouldRepaint(_AnalogPainter old) => old.t.second != t.second || old.t.minute != t.minute || old.accent != accent;
}
