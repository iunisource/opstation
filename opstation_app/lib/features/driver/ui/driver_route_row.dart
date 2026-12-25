import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:printing/printing.dart';

import '../../../shared/widgets/generating_overlay.dart';
import '../../auth/providers/auth_controller.dart';
import '../../dispatch/models/delivery.dart';
import '../../dispatch/pdf/delivery_pdf_builder.dart';
import '../services/driver_report_context_builder.dart';
import 'driver_colors.dart';
import 'driver_i18n.dart';
import 'driver_widgets.dart';

/// The time of day the way a driver says it: Urdu صبح 9:15, دوپہر 3:38, شام 6:40, رات 11:20;
/// English 9:15 AM.
String driverTime(DateTime t, DriverLang lang) {
  if (lang == DriverLang.english) return DateFormat('h:mm a').format(t);
  final h12 = t.hour % 12 == 0 ? 12 : t.hour % 12;
  final mm = t.minute.toString().padLeft(2, '0');
  final word = t.hour < 12
      ? 'صبح'
      : t.hour < 16
          ? 'دوپہر'
          : t.hour < 19
              ? 'شام'
              : 'رات';
  return '$word $h12:$mm';
}

/// A plain clock time for a small line (9:15 AM / 09:15), always left to right.
String driverTimeLtr(DateTime t, DriverLang lang) =>
    DateFormat('h:mm a').format(t);

/// The same row on the home screen and on Past routes: type icon first (truck = route, add_road =
/// free route, crossed circle = cancelled), time and vehicle number, then the green / red / yellow
/// boxes. A free route shows its visit count with a pin (also 0). One tap opens the route.
class DriverRouteRow extends ConsumerWidget {
  final Delivery delivery;
  final String? vehicle;
  final VoidCallback onTap;

  /// Past routes: the small grey "far from shop" count.
  final int farCount;
  final Widget? trailing;
  const DriverRouteRow({
    super.key,
    required this.delivery,
    required this.onTap,
    this.vehicle,
    this.farCount = 0,
    this.trailing,
  });

  Widget _box(Color bg, Widget icon, String text, Color fg) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration:
            BoxDecoration(color: bg, borderRadius: BorderRadius.circular(10)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          textDirection: TextDirection.ltr,
          children: [
            icon,
            const SizedBox(width: 4),
            Text(text,
                textDirection: TextDirection.ltr,
                style: TextStyle(
                    fontSize: 16, fontWeight: FontWeight.w900, color: fg)),
          ],
        ),
      );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lang = ref.watch(driverLangProvider);
    final d = delivery;
    final cancelled = d.status == DeliveryStatus.cancelled;
    final when = d.completedAt ?? d.startedAt ?? d.createdAt;
    final pickupsOnly = !d.hasDeliveries;
    final cash = d.cashCollected;
    final IconData typeIcon = cancelled
        ? Icons.do_not_disturb_on_outlined
        : d.isFreeRoute
            ? Icons.add_road
            : Icons.local_shipping;
    Widget boxes;
    if (cancelled) {
      boxes = Bi.w('cancelled',
          color: DC.mute, urSize: 16, enSize: 11, shrink: false);
    } else if (d.isFreeRoute) {
      boxes = _box(
          DC.blue.withOpacity(0.14),
          Icon(Icons.place, size: 18, color: DC.blue),
          '${d.stops.length}',
          DC.blue);
    } else {
      boxes = Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          if (d.deliveredCount > 0)
            _box(
              DC.green,
              GoodsIcon(
                  badge: pickupsOnly ? GoodsBadge.pickup : GoodsBadge.delivered,
                  size: 18,
                  color: Colors.white,
                  onDark: true),
              '${d.deliveredCount}',
              Colors.white,
            ),
          if (d.failedCount > 0)
            _box(
                DC.red,
                const GoodsIcon(
                    badge: GoodsBadge.notDone,
                    size: 18,
                    color: Colors.white,
                    onDark: true),
                '${d.failedCount}',
                Colors.white),
          if (cash > 0)
            _box(DC.yellow, const Icon(Icons.payments, size: 18, color: DC.dk),
                rs(cash), DC.dk),
        ],
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: cancelled ? DC.grey : DC.card,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 56),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: [
                // truck turns around in Urdu; the free-route and cancelled icons do not
                if (typeIcon == Icons.local_shipping)
                  TruckIcon(size: 26, color: cancelled ? DC.mute : DC.ink)
                else
                  Icon(typeIcon, size: 26, color: cancelled ? DC.mute : DC.ink),
                const SizedBox(width: 10),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    LtrText(driverTime(when, lang),
                        style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w800,
                            color: DC.ink)),
                    if ((vehicle ?? '').isNotEmpty)
                      Container(
                        margin: const EdgeInsets.only(top: 2),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 1),
                        decoration: BoxDecoration(
                            border: Border.all(color: DC.mute),
                            borderRadius: BorderRadius.circular(6)),
                        child: LtrText(vehicle!,
                            style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: DC.mute)),
                      ),
                  ],
                ),
                const SizedBox(width: 10),
                Expanded(
                    child: Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: boxes)),
                if (farCount > 0) ...[
                  const SizedBox(width: 6),
                  Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(Icons.wrong_location_outlined,
                        size: 16, color: DC.mute),
                    const SizedBox(width: 2),
                    LtrText('$farCount',
                        style: TextStyle(
                            fontSize: 13,
                            color: DC.mute,
                            fontWeight: FontWeight.w700)),
                  ]),
                ],
                if (trailing != null) ...[
                  const SizedBox(width: 4),
                  trailing!,
                ],
                const SizedBox(width: 2),
                Icon(Icons.chevron_right, size: 24, color: DC.mute),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The route's PDF report (same file as the Job screen makes): distances worked out first, the
/// report still made without them when that fails.
Future<void> driverRoutePdf(
    BuildContext context, WidgetRef ref, Delivery d) async {
  final user = ref.read(authControllerProvider).valueOrNull;
  final orgName = user?.organizationName ?? 'Opstation';
  try {
    final bytes = await withGenerating(context, () async {
      DriverReportContext? route;
      try {
        route = await ref.read(driverReportContextBuilderProvider).build(d);
      } catch (_) {}
      return Uint8List.fromList(
        await DeliveryPdfBuilder.build(
            delivery: d, orgName: orgName, route: route),
      );
    });
    final filename =
        'delivery_${d.id.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_')}.pdf';
    await Printing.sharePdf(bytes: bytes, filename: filename);
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('PDF error: $e')));
    }
  }
}
