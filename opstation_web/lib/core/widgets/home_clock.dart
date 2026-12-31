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
    final timeSize = phone ? 16.0 : 20.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text.rich(
          TextSpan(children: [
            TextSpan(text: DateFormat('hh:mm').format(_now)),
            TextSpan(text: ' ${DateFormat('a').format(_now)}', style: TextStyle(fontSize: phone ? 11 : 12)),
          ]),
          style: TextStyle(fontSize: timeSize, height: 1.2, color: AppTheme.textSecondary, fontFeatures: const [FontFeature.tabularFigures()]),
        ),
        if (w >= 320)
          Text(DateFormat(phone ? 'EEE, d MMM y' : 'EEEE, d MMMM y').format(_now),
              style: TextStyle(fontSize: phone ? 11 : 12, color: AppTheme.textSecondary.withValues(alpha: 0.75))),
      ],
    );
  }
}
