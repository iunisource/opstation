import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../dispatch/models/delivery.dart';
import '../ui/driver_colors.dart';
import '../ui/driver_i18n.dart';
import '../ui/driver_route_row.dart';
import '../ui/driver_widgets.dart';

/// Shown when a route has just ended (also after "end early"): a blue screen with the flag, the cash
/// as the largest number, delivered and not done, the distance, then one small line with the start
/// time, end time and how long it took, then the PDF button and OK. OK goes back to the home screen
/// (the page pops true).
class DriverTripEnded extends ConsumerWidget {
  final Delivery delivery;

  /// Kilometres, or null when fewer than two points were recorded (a dash is shown).
  final double? km;
  final String? vehicle;
  const DriverTripEnded(
      {super.key, required this.delivery, required this.km, this.vehicle});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    DC.sync(context);
    final lang = ref.watch(driverLangProvider);
    final d = delivery;
    final start = d.startedAt;
    final end = d.completedAt ?? DateTime.now();
    final mins = start == null ? null : end.difference(start).inMinutes;
    final dur = mins == null
        ? ''
        : (mins >= 60 ? '${mins ~/ 60}h ${mins % 60}m' : '${mins}m');
    final pickupsOnly = !d.hasDeliveries;
    final kmText = km == null
        ? '—'
        : (km! >= 100 ? km!.toStringAsFixed(0) : km!.toStringAsFixed(1));

    Widget small(Color bg, Color fg, Widget icon, String value) => Expanded(
          child: Container(
            constraints: const BoxConstraints(minHeight: 46),
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 8),
            decoration: BoxDecoration(
                color: bg, borderRadius: BorderRadius.circular(14)),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              textDirection: TextDirection.ltr,
              children: [
                icon,
                const SizedBox(width: 6),
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(value,
                        textDirection: TextDirection.ltr,
                        style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w900,
                            color: fg)),
                  ),
                ),
              ],
            ),
          ),
        );

    return DriverScope(
      child: DriverDir(
        child: Scaffold(
          backgroundColor: DC.blue,
          body: SafeArea(
            child: LayoutBuilder(
              builder: (context, c) => SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: c.maxHeight),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
                    child: Column(
                      children: [
                        const SizedBox(height: 8),
                        Container(
                          width: 64,
                          height: 64,
                          decoration: const BoxDecoration(
                              color: Colors.white, shape: BoxShape.circle),
                          child:
                              const Icon(Icons.flag, size: 36, color: DC.blue),
                        ),
                        const SizedBox(height: 8),
                        Bi.w('jobdone',
                            color: Colors.white,
                            urSize: 28,
                            enSize: 14,
                            align: TextAlign.center),
                        if ((vehicle ?? '').isNotEmpty) ...[
                          const SizedBox(height: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 2),
                            decoration: BoxDecoration(
                                border: Border.all(color: Colors.white70),
                                borderRadius: BorderRadius.circular(6)),
                            child: LtrText(vehicle!,
                                style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                    fontWeight: FontWeight.w700)),
                          ),
                        ],
                        const SizedBox(height: 16),
                        // the cash is the largest number on the page
                        if (!pickupsOnly)
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(
                                vertical: 14, horizontal: 14),
                            decoration: BoxDecoration(
                                color: DC.yellow,
                                borderRadius: BorderRadius.circular(22)),
                            child: Column(children: [
                              Bi.w('totalcash',
                                  color: DC.dk,
                                  urSize: 18,
                                  enSize: 11,
                                  align: TextAlign.center),
                              FittedBox(
                                fit: BoxFit.scaleDown,
                                child: LtrText(rs(d.cashCollected),
                                    style: const TextStyle(
                                        fontSize: 60,
                                        fontWeight: FontWeight.w900,
                                        color: DC.dk,
                                        height: 1.15)),
                              ),
                            ]),
                          ),
                        const SizedBox(height: 10),
                        Row(children: [
                          small(
                              DC.green,
                              Colors.white,
                              GoodsIcon(
                                  badge: pickupsOnly
                                      ? GoodsBadge.pickup
                                      : GoodsBadge.delivered,
                                  size: 22,
                                  color: Colors.white,
                                  onDark: true),
                              '${d.deliveredCount}/${d.stops.length}'),
                          const SizedBox(width: 8),
                          small(
                              DC.red,
                              Colors.white,
                              const GoodsIcon(
                                  badge: GoodsBadge.notDone,
                                  size: 22,
                                  color: Colors.white,
                                  onDark: true),
                              '${d.failedCount}'),
                        ]),
                        const SizedBox(height: 10),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                              vertical: 8, horizontal: 14),
                          decoration: BoxDecoration(
                              color: DC.card,
                              borderRadius: BorderRadius.circular(18)),
                          child: Column(children: [
                            Bi.w('totaldist',
                                color: DC.ink,
                                urSize: 17,
                                enSize: 11,
                                align: TextAlign.center),
                            Ltr(
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment:
                                      CrossAxisAlignment.baseline,
                                  textBaseline: TextBaseline.alphabetic,
                                  children: [
                                    Text(kmText,
                                        style: const TextStyle(
                                            fontSize: 40,
                                            fontWeight: FontWeight.w900,
                                            color: DC.blue,
                                            height: 1.1)),
                                    if (km != null) ...[
                                      const SizedBox(width: 6),
                                      const Text('km',
                                          style: TextStyle(
                                              fontSize: 20,
                                              fontWeight: FontWeight.w900,
                                              color: DC.blue)),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                          ]),
                        ),
                        if (start != null) ...[
                          const SizedBox(height: 10),
                          LtrText(
                              '${driverTimeLtr(start, lang)}  →  ${driverTimeLtr(end, lang)}   ·   $dur',
                              style: const TextStyle(
                                  fontSize: 14,
                                  color: Colors.white,
                                  fontWeight: FontWeight.w700)),
                        ],
                        const SizedBox(height: 18),
                        SizedBox(
                          width: double.infinity,
                          height: 52,
                          child: OutlinedButton.icon(
                            onPressed: () => driverRoutePdf(context, ref, d),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.white,
                              side: const BorderSide(
                                  color: Colors.white, width: 2),
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(16)),
                            ),
                            icon: const Icon(Icons.picture_as_pdf_outlined,
                                size: 24),
                            label: Bi.w('pdf',
                                color: Colors.white, urSize: 18, enSize: 11),
                          ),
                        ),
                        const SizedBox(height: 10),
                        SizedBox(
                          width: double.infinity,
                          height: 56,
                          child: ElevatedButton(
                            onPressed: () => Navigator.of(context).pop(true),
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
