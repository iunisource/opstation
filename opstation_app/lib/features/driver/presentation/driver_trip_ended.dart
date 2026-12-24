import 'package:flutter/material.dart';

import '../../dispatch/models/delivery.dart';
import '../ui/driver_colors.dart';
import '../ui/driver_i18n.dart';

/// Shown when a trip has just been ended: a blue screen with the total distance, the time it took
/// and the delivered / not-done / cash counters.
class DriverTripEnded extends StatelessWidget {
  final Delivery delivery;
  final double km;
  const DriverTripEnded({super.key, required this.delivery, required this.km});

  String _two(int n) => n.toString().padLeft(2, '0');
  String _clock(DateTime t) => '${_two(t.hour)}:${_two(t.minute)}';

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    final d = delivery;
    final start = d.startedAt;
    final end = d.completedAt ?? DateTime.now();
    final mins = start == null ? null : end.difference(start).inMinutes;
    final dur = mins == null
        ? ''
        : (mins >= 60 ? '${mins ~/ 60}h ${mins % 60}m' : '${mins}m');
    final pickupsOnly = !d.hasDeliveries;
    final kmText = km >= 100 ? km.toStringAsFixed(0) : km.toStringAsFixed(1);

    Widget box(Color bg, Color fg, String value, String key, {int flex = 1}) =>
        Expanded(
          flex: flex,
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
            decoration: BoxDecoration(
                color: bg, borderRadius: BorderRadius.circular(16)),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(value,
                      style: TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w900,
                          color: fg)),
                ),
                Bi.w(key,
                    color: fg, urSize: 13, enSize: 10, align: TextAlign.center),
              ],
            ),
          ),
        );

    return DriverScope(
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Scaffold(
          backgroundColor: DC.blue,
          body: SafeArea(
            child: LayoutBuilder(
              builder: (context, c) => SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: c.maxHeight),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 20, 20, 20),
                    child: Column(
                      children: [
                        const SizedBox(height: 12),
                        Container(
                          width: 72,
                          height: 72,
                          decoration: const BoxDecoration(
                              color: Colors.white, shape: BoxShape.circle),
                          child:
                              const Icon(Icons.flag, size: 40, color: DC.blue),
                        ),
                        const SizedBox(height: 10),
                        Bi.w('jobdone',
                            color: Colors.white,
                            urSize: 30,
                            enSize: 14,
                            align: TextAlign.center),
                        const SizedBox(height: 18),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
                          decoration: BoxDecoration(
                              color: DC.card,
                              borderRadius: BorderRadius.circular(24)),
                          child: Column(
                            children: [
                              Bi.w('totaldist',
                                  color: DC.ink,
                                  urSize: 20,
                                  enSize: 12,
                                  align: TextAlign.center),
                              const SizedBox(height: 4),
                              FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment:
                                      CrossAxisAlignment.baseline,
                                  textBaseline: TextBaseline.alphabetic,
                                  children: [
                                    Text(
                                      kmText,
                                      style: const TextStyle(
                                        fontSize: 84,
                                        fontWeight: FontWeight.w900,
                                        color: DC.blue,
                                        height: 1.1,
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    const Text(
                                      'km',
                                      style: TextStyle(
                                          fontSize: 30,
                                          fontWeight: FontWeight.w900,
                                          color: DC.blue),
                                    ),
                                  ],
                                ),
                              ),
                              if (start != null) ...[
                                const SizedBox(height: 8),
                                Divider(color: DC.line, height: 1),
                                const SizedBox(height: 10),
                                Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Text(
                                      '${_clock(start)} → ${_clock(end)}',
                                      style: TextStyle(
                                          fontSize: 14,
                                          fontWeight: FontWeight.w700,
                                          color: DC.ink),
                                    ),
                                    Text(dur,
                                        style: TextStyle(
                                            fontSize: 14,
                                            fontWeight: FontWeight.w700,
                                            color: DC.ink)),
                                  ],
                                ),
                              ],
                              const SizedBox(height: 8),
                              Bi.w('distnote',
                                  color: DC.mute,
                                  urSize: 13,
                                  enSize: 10,
                                  bold: false,
                                  align: TextAlign.center),
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),
                        Row(
                          children: [
                            box(
                                DC.green,
                                Colors.white,
                                '${d.deliveredCount}/${d.stops.length}',
                                pickupsOnly ? 'pickedup' : 'delivered'),
                            const SizedBox(width: 8),
                            box(DC.red, Colors.white, '${d.failedCount}',
                                'notdone'),
                            if (!pickupsOnly) ...[
                              const SizedBox(width: 8),
                              box(DC.yellow, DC.dk, rs(d.cashCollected),
                                  'cashone',
                                  flex: 2),
                            ],
                          ],
                        ),
                        const SizedBox(height: 28),
                        SizedBox(
                          width: double.infinity,
                          height: 68,
                          child: ElevatedButton(
                            onPressed: () => Navigator.of(context).pop(),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.white,
                              foregroundColor: DC.blue,
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(18)),
                            ),
                            child: Bi.w('ok',
                                color: DC.blue,
                                urSize: 24,
                                enSize: 14,
                                align: TextAlign.center),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
