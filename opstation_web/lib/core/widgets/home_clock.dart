import 'dart:async';
import 'dart:ui' show FontFeature;
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../theme/app_theme.dart';

/// Subtle date + clock for the home screens (right-aligned). Ticks once a minute,
/// uses the device's own time. Very narrow screens show only the time.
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

  // Wake up right at the start of each minute.
  void _schedule() {
    final n = DateTime.now();
    final wait = Duration(seconds: 60 - n.second, milliseconds: -n.millisecond);
    _t = Timer(wait.isNegative ? const Duration(seconds: 1) : wait, () {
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
    final date = DateFormat(phone ? 'EEE, d MMM y' : 'EEEE, d MMMM y').format(_now);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: phone ? 10 : 14, vertical: phone ? 6 : 8),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppTheme.border),
        boxShadow: const [BoxShadow(color: Color(0x0F0F172A), blurRadius: 8, offset: Offset(0, 2))],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text.rich(
            TextSpan(children: [
              TextSpan(text: DateFormat('hh:mm').format(_now)),
              TextSpan(text: ' ${DateFormat('a').format(_now)}',
                  style: TextStyle(fontSize: phone ? 11 : 13, fontWeight: FontWeight.w700)),
            ]),
            style: TextStyle(
                fontSize: phone ? 18 : 24, height: 1.15, fontWeight: FontWeight.w800, color: ink, letterSpacing: -0.4,
                fontFeatures: const [FontFeature.tabularFigures()]),
          ),
          if (w >= 320) ...[
            const SizedBox(height: 2),
            Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.calendar_today_outlined, size: phone ? 11 : 12, color: ink),
              const SizedBox(width: 5),
              Text(date, style: TextStyle(fontSize: phone ? 11 : 12.5, fontWeight: FontWeight.w600, color: ink)),
            ]),
          ],
        ],
      ),
    );
  }
}
