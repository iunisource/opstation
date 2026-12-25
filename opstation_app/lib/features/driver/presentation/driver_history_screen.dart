import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart' show DateFormat;

import '../../auth/providers/auth_controller.dart';
import '../../dispatch/data/delivery_repository.dart';
import '../../dispatch/models/delivery.dart';
import '../services/route_vehicle.dart';
import '../ui/driver_colors.dart';
import '../ui/driver_i18n.dart';
import '../ui/driver_route_row.dart';

/// Past routes: one page for what used to be History and Reports. The same finished and cancelled
/// routes as before (same data), in the driver's colours and language, grouped by day with that
/// day's cash. Filters: 7 days (first and selected), 30 days, this month, all, and a calendar.
/// One tap opens the route; a PDF button on each row makes its report.
class DriverHistoryScreen extends ConsumerStatefulWidget {
  const DriverHistoryScreen({super.key});

  @override
  ConsumerState<DriverHistoryScreen> createState() =>
      _DriverHistoryScreenState();
}

class _DriverHistoryScreenState extends ConsumerState<DriverHistoryScreen> {
  String _preset = 'd7';
  DateTimeRange? _custom;

  DateTimeRange? get _range {
    final now = DateTime.now();
    final end = DateTime(now.year, now.month, now.day, 23, 59, 59);
    if (_custom != null) {
      final c = _custom!;
      return DateTimeRange(
          start: c.start,
          end: DateTime(c.end.year, c.end.month, c.end.day, 23, 59, 59));
    }
    switch (_preset) {
      case 'd7':
        return DateTimeRange(
            start: DateTime(now.year, now.month, now.day)
                .subtract(const Duration(days: 6)),
            end: end);
      case 'd30':
        return DateTimeRange(
            start: DateTime(now.year, now.month, now.day)
                .subtract(const Duration(days: 29)),
            end: end);
      case 'thismonth':
        return DateTimeRange(start: DateTime(now.year, now.month, 1), end: end);
      default:
        return null; // all
    }
  }

  Future<List<Delivery>> _load() async {
    final user = ref.read(authControllerProvider).valueOrNull;
    if (user == null) return [];
    final r = _range;
    return ref.read(deliveryRepositoryProvider).list(
          statuses: const {DeliveryStatus.completed, DeliveryStatus.cancelled},
          driverId: user.id,
          from: r?.start,
          to: r?.end,
        );
  }

  Future<void> _pickCustom() async {
    final now = DateTime.now();
    final picked = await showDateRangePicker(
      context: context,
      initialDateRange: _custom,
      firstDate: DateTime(now.year - 3),
      lastDate: DateTime(now.year, now.month, now.day),
    );
    if (picked != null) setState(() => _custom = picked);
  }

  List<(DateTime, List<Delivery>)> _groupByDay(List<Delivery> items) {
    final map = <DateTime, List<Delivery>>{};
    for (final d in items) {
      final w = d.completedAt ?? d.createdAt;
      map.putIfAbsent(DateTime(w.year, w.month, w.day), () => []).add(d);
    }
    final e = map.entries.toList()..sort((a, b) => b.key.compareTo(a.key));
    return [for (final x in e) (x.key, x.value)];
  }

  static const _wd = ['پیر', 'منگل', 'بدھ', 'جمعرات', 'جمعہ', 'ہفتہ', 'اتوار'];
  static const _mo = [
    'جنوری', 'فروری', 'مارچ', 'اپریل', 'مئی', 'جون',
    'جولائی', 'اگست', 'ستمبر', 'اکتوبر', 'نومبر', 'دسمبر'
  ];

  Widget _dayTitle(DateTime day, DriverLang lang) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final yest = today.subtract(const Duration(days: 1));
    final urdu = lang != DriverLang.english;
    if (day == today) {
      return Bi.w('today', color: DC.ink, urSize: 19, enSize: 12);
    }
    if (day == yest) {
      return Bi.w('yesterday', color: DC.ink, urSize: 19, enSize: 12);
    }
    final ur = '${_wd[day.weekday - 1]} ${day.day} ${_mo[day.month - 1]}';
    final en = DateFormat('EEE d MMM').format(day);
    return Text(urdu ? ur : en,
        style: TextStyle(
            fontFamily: urdu ? kUrduFont : null,
            fontSize: urdu ? 19 : 14,
            fontWeight: FontWeight.w800,
            color: DC.ink));
  }

  Widget _chip(String key, String wordKey) {
    final sel = _custom == null && _preset == key;
    return Padding(
      padding: const EdgeInsetsDirectional.only(end: 8),
      child: InkWell(
        borderRadius: BorderRadius.circular(22),
        onTap: () => setState(() {
          _custom = null;
          _preset = key;
        }),
        child: Container(
          constraints: const BoxConstraints(minHeight: 44, minWidth: 56),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          alignment: Alignment.center,
          decoration: BoxDecoration(
              color: sel ? DC.blue : DC.card,
              borderRadius: BorderRadius.circular(22),
              border: Border.all(color: sel ? DC.blue : DC.line)),
          child: Bi.w(wordKey,
              color: sel ? Colors.white : DC.ink,
              urSize: 16,
              enSize: 11,
              align: TextAlign.center),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    final lang = ref.watch(driverLangProvider);
    final vehicles = ref.watch(routeVehiclesProvider).valueOrNull ?? const {};
    return DriverScope(
      child: DriverDir(
        child: Scaffold(
          backgroundColor: DC.bg,
          appBar: AppBar(
            backgroundColor: DC.card,
            foregroundColor: DC.ink,
            surfaceTintColor: DC.card,
            toolbarHeight: 58,
            leading: const BackButton(),
            title: Bi.w('pastroute', color: DC.ink, urSize: 22, enSize: 12),
          ),
          body: Column(children: [
            Container(
              color: DC.card,
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(children: [
                  _chip('d7', 'd7'),
                  _chip('d30', 'd30'),
                  _chip('thismonth', 'thismonth'),
                  _chip('all', 'all'),
                  if (_custom != null)
                    Padding(
                      padding: const EdgeInsetsDirectional.only(end: 8),
                      child: Container(
                        constraints: const BoxConstraints(minHeight: 44),
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                            color: DC.blue,
                            borderRadius: BorderRadius.circular(22)),
                        child: LtrText(
                            '${DateFormat('d MMM').format(_custom!.start)} – ${DateFormat('d MMM').format(_custom!.end)}',
                            style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w800,
                                fontSize: 14)),
                      ),
                    ),
                  SizedBox(
                    width: 48,
                    height: 48,
                    child: IconButton(
                      icon: Icon(Icons.calendar_month, size: 26, color: DC.ink),
                      onPressed: _pickCustom,
                    ),
                  ),
                ]),
              ),
            ),
            Expanded(
              child: FutureBuilder<List<Delivery>>(
                key: ValueKey('$_preset|${_custom?.start}|${_custom?.end}'),
                future: _load(),
                builder: (context, snap) {
                  if (snap.connectionState == ConnectionState.waiting) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  final list = snap.data ?? const <Delivery>[];
                  if (list.isEmpty) {
                    return Center(
                        child: Padding(
                      padding: const EdgeInsets.all(32),
                      child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.history, size: 64, color: DC.mute),
                            const SizedBox(height: 10),
                            Bi.w('nojob',
                                color: DC.ink,
                                urSize: 20,
                                enSize: 12,
                                align: TextAlign.center),
                          ]),
                    ));
                  }
                  final groups = _groupByDay(list);
                  return ListView.builder(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                    itemCount: groups.length,
                    itemBuilder: (_, i) {
                      final (day, items) = groups[i];
                      final cash =
                          items.fold<int>(0, (s, d) => s + d.cashCollected);
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(top: 10, bottom: 6),
                            child: Row(children: [
                              Expanded(child: _dayTitle(day, lang)),
                              if (cash > 0)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 8, vertical: 3),
                                  decoration: BoxDecoration(
                                      color: DC.yellow,
                                      borderRadius: BorderRadius.circular(8)),
                                  child: LtrText(rs(cash),
                                      style: const TextStyle(
                                          fontSize: 14,
                                          fontWeight: FontWeight.w900,
                                          color: DC.dk)),
                                ),
                            ]),
                          ),
                          for (final d in items)
                            DriverRouteRow(
                              delivery: d,
                              vehicle: vehicles[d.id],
                              farCount: d.outsideGeofenceCount,
                              onTap: () => context.push(d.isFreeRoute &&
                                      d.status == DeliveryStatus.inProgress
                                  ? '/driver/free-route/${d.id}'
                                  : '/driver/delivery/${d.id}'),
                              trailing: SizedBox(
                                width: 44,
                                height: 44,
                                child: IconButton(
                                  padding: EdgeInsets.zero,
                                  icon: Icon(Icons.picture_as_pdf_outlined,
                                      size: 24, color: DC.ink),
                                  onPressed: () =>
                                      driverRoutePdf(context, ref, d),
                                ),
                              ),
                            ),
                        ],
                      );
                    },
                  );
                },
              ),
            ),
          ]),
        ),
      ),
    );
  }
}
