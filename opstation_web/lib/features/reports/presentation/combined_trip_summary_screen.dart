import '../../../core/utils/report_trail.dart';
import '../../../core/utils/reimb.dart';
import '../../../core/utils/route_distances.dart';
import 'package:flutter/material.dart';
import '../../team/services/trip_sessions.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:intl/intl.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/responsive.dart';
import '../../../core/widgets/salesperson_picker.dart';
import '../../auth/auth_controller.dart';
import '../pdf/report_pdf_builder.dart';
import 'package:opstation_web/core/pdf/pdf_output.dart';
import 'package:opstation_web/core/widgets/generating_overlay.dart';

/// Combined Trip Summary — a multi-date, distance-only reimbursement sheet.
/// Pick a salesperson (or all) and a date range; each day's total road
/// distance is aggregated with a grand total. The generated PDF leaves the
/// per-km rate and total amount blank for finance to fill in.
class CombinedTripSummaryScreen extends ConsumerStatefulWidget {
  const CombinedTripSummaryScreen({super.key});

  @override
  ConsumerState<CombinedTripSummaryScreen> createState() =>
      _CombinedTripSummaryScreenState();
}

class _DayRow {
  final DateTime date;
  final String userId;
  final String salesperson;
  final Set<String> routes = {};
  double km = 0;
  /// Same salesperson, same weekday one week earlier. Null = no trip that day.
  double? lastWeekKm;
  /// Part of [km] that came from ABANDONED trips (ended with no visits, not
  /// restarted). Counted, but flagged so a manager can approve or strike it.
  double abandonedKm = 0;
  int trips = 0;
  /// A trip of this day was measured in a straight line (road distance was unavailable).
  bool straight = false;
  _DayRow({required this.date, required this.userId, required this.salesperson});
}

class _CombinedTripSummaryScreenState
    extends ConsumerState<CombinedTripSummaryScreen> {
  bool _loading = true;
  String? _error;
  DateTimeRange? _range;
  String? _selectedUserId;

  List<Map<String, dynamic>> _users = [];
  List<_DayRow> _rows = [];
  double? _rate; // Admin Settings → Rate per km on Trip Summaries
  double? _allow; // Admin Settings → Allowance per day on Trip Summaries
  /// Per-trip km for Reimbursement Approvals (SQL 466): {trip, day, km, user}.
  List<Map<String, dynamic>> _tripLines = [];
  double _grandKm = 0;
  double _grandLastWeekKm = 0;
  double _grandAbandonedKm = 0;
  // Abandoned trips (ended with no visits) are left out unless switched on.
  bool _includeAbandoned = false;
  int _abandonedCount = 0;
  /// Days (in the range) with a trip measured in a straight line, e.g. 'Thu 3 Dec'.
  List<String> _straightDays = [];
  String? _straightWhy;
  List<String> _failReasons = [];
  double _abandonedLeftKm = 0;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _range = DateTimeRange(start: DateTime(now.year, now.month, 1), end: now);
    _load();
  }

  /// A trip needs a road lookup only when it has two or more points to join.
  static bool _needsRoad(Map<String, dynamic> trip, TripReportContext c) {
    // No verified visit = nothing to measure (the report skips the road lookup), so it is not a fallback.
    if (c.orderedVerifiedVisits.isEmpty) return false;
    final n = (trip['start_lat'] != null && trip['start_lng'] != null ? 1 : 0) +
        c.orderedVerifiedVisits.length +
        (trip['end_lat'] != null && trip['end_lng'] != null ? 1 : 0);
    return n >= 2;
  }

  /// Road distance of one trip. If the server does not answer (the report would quietly fall back
  /// to a shorter straight line), ask again twice before giving up.
  static Future<TripReportContext> _measure(Map<String, dynamic> trip, List<Map<String, dynamic>> visits,
      Map<String, Map<String, dynamic>> customers) async {
    var c = await TripReportContext.buildRoadDistanceOnly(trip: trip, visits: visits, customersById: customers);
    for (var a = 0; a < 2 && !c.usedGoogle && _needsRoad(trip, c); a++) {
      // A reached daily limit (or a missing key) will not clear in a few seconds — do not wait for it.
      if (const {'daily_limit', 'no_key', 'access', 'too_many_points'}.contains(roadLegsLastFailure)) break;
      await Future.delayed(Duration(milliseconds: 1200 * (a + 1)));
      c = await TripReportContext.buildRoadDistanceOnly(trip: trip, visits: visits, customersById: customers);
    }
    return c;
  }

  Future<void> _load() async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) {
      setState(() {
        _error = 'No organization on the current user session.';
        _loading = false;
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final client = Supabase.instance.client;
      // Everything that does not depend on anything else is read at the same time.
      final rangeStart = DateTime(_range!.start.year, _range!.start.month, _range!.start.day);
      // One extra week before the range so each day can show last week's distance.
      final start = rangeStart.subtract(const Duration(days: 7));
      final end = _range!.end.add(const Duration(days: 1));
      Future<List<Map<String, dynamic>>> loadTrips() async {
        if (_selectedUserId != null) {
          final r = await client
              .from('trips')
              .select()
              .eq('org_id', orgId)
              .eq('user_id', _selectedUserId!)
              .gte('started_at', start.toUtc().toIso8601String())
              .lte('started_at', end.toUtc().toIso8601String())
              .order('started_at', ascending: true);
          return List<Map<String, dynamic>>.from(r);
        }
        final r = await client
            .from('trips')
            .select()
            .eq('org_id', orgId)
            .gte('started_at', start.toUtc().toIso8601String())
            .lte('started_at', end.toUtc().toIso8601String())
            .order('started_at', ascending: true);
        return List<Map<String, dynamic>>.from(r);
      }
      Future<List<Map<String, dynamic>>> loadUsers() async {
        final r = await client.from('users').select('id, name').eq('org_id', orgId).eq('role', 'salesperson');
        return List<Map<String, dynamic>>.from(r);
      }
      final first = await Future.wait<dynamic>([
        loadUsers(),
        loadTrips(),
        reimbRateForScreen(orgId),
        reimbAllowanceForScreen(orgId),
      ]);
      final users = first[0] as List<Map<String, dynamic>>;
      final trips = first[1] as List<Map<String, dynamic>>;
      final rate = first[2] as double?;
      final allow = first[3] as double?;

      final tripList = List<Map<String, dynamic>>.from(trips);
      final tripIds = tripList.map((t) => t['id'] as String).toList();

      final visitsByTrip = <String, List<Map<String, dynamic>>>{};
      final customersById = <String, Map<String, dynamic>>{};
      if (tripIds.isNotEmpty) {
        final v = <Map<String, dynamic>>[];
        // All the batches at once (they used to be one after another).
        final vParts = await Future.wait([
          for (var i = 0; i < tripIds.length; i += 40)
            (() async => List<Map<String, dynamic>>.from(await client
                .from('visits')
                .select()
                .inFilter('trip_id', tripIds.sublist(i, i + 40 > tripIds.length ? tripIds.length : i + 40))))(),
        ]);
        for (final part in vParts) {
          v.addAll(part);
        }
        for (final row in v) {
          final m = Map<String, dynamic>.from(row);
          (visitsByTrip[m['trip_id'] as String] ??= []).add(m);
        }
        final custIds = v
            .map((r) => r['customer_id'] as String?)
            .whereType<String>()
            .toSet()
            .toList();
        final cParts = await Future.wait([
          for (var i = 0; i < custIds.length; i += 40)
            (() async => List<Map<String, dynamic>>.from(await client
                .from('customers')
                .select('id, shop_name, code')
                .inFilter('id', custIds.sublist(i, i + 40 > custIds.length ? custIds.length : i + 40))))(),
        ]);
        for (final part in cParts) {
          for (final row in part) {
            final m = Map<String, dynamic>.from(row);
            customersById[m['id'] as String] = m;
          }
        }
      }

      // Aggregate distance per (salesperson, calendar day).
      final acc = <String, _DayRow>{};
      final tripLines = <Map<String, dynamic>>[];
      // A quick restart counts as one trip (distance from the FIRST start).
      // Abandoned trips (ended with no visits, not restarted): their km COUNT
      // but are flagged for review; they don't count as trips.
      final sessions = TripSessions.collapse(
          tripList, (id) => (visitsByTrip[id] ?? const []).length);
      // Road distance per trip (Google via the server, saved per trip; straight
      // lines if unavailable), a few trips at a time.
      final ctxs = List<TripReportContext?>.filled(sessions.length, null);
      // Saved road distances of every trip in ONE request, so only trips never measured before
      // go to the server function one by one.
      resetRoadLegsFailure();
      await prefetchRoadLegs(orgId, [
        for (final t in sessions)
          TripReportContext.roadPoints(
              trip: t, visits: visitsByTrip[t['id']] ?? const <Map<String, dynamic>>[], customersById: customersById),
      ]);
      for (var i = 0; i < sessions.length; i += 6) {
        final end = i + 6 > sessions.length ? sessions.length : i + 6;
        final part = await Future.wait([
          for (var k = i; k < end; k++)
            _measure(
              sessions[k],
              visitsByTrip[sessions[k]['id']] ?? const <Map<String, dynamic>>[],
              customersById,
            ),
        ]);
        for (var k = i; k < end; k++) {
          ctxs[k] = part[k - i];
        }
      }
      var abCount = 0;
      var abKm = 0.0;
      for (var si = 0; si < sessions.length; si++) {
        final t = sessions[si];
        final abandoned = t['_abandoned'] == true;
        if (abandoned && !_includeAbandoned) {
          final sa = DateTime.tryParse('${t['started_at'] ?? ''}')?.toLocal();
          if (sa != null && !DateTime(sa.year, sa.month, sa.day).isBefore(rangeStart)) {
            abCount++;
            abKm += ctxs[si]?.totalDistanceKm ?? 0;
          }
          continue;
        }
        final startedAt = t['started_at'] as String?;
        if (startedAt == null) continue;
        final dt = DateTime.parse(startedAt).toLocal();
        final d = DateTime(dt.year, dt.month, dt.day);
        final uid = t['user_id'] as String? ?? '';
        final key = '$uid|${d.toIso8601String()}';
        final row = acc.putIfAbsent(
          key,
          () => _DayRow(date: d, userId: uid, salesperson: t['user_name'] as String? ?? '-'),
        );
        final ctx = ctxs[si]!;
        if (!ctx.usedGoogle && _needsRoad(t, ctx)) row.straight = true;
        row.km += ctx.totalDistanceKm;
        tripLines.add({'trip': t['id'], 'day': d, 'km': ctx.totalDistanceKm, 'user': uid, 'straight': !ctx.usedGoogle && _needsRoad(t, ctx)});
        if (abandoned) {
          row.abandonedKm += ctx.totalDistanceKm;
        } else {
          row.trips += 1;
        }
        final rn = (t['route_name'] as String?)?.trim() ?? '';
        if (rn.isNotEmpty) row.routes.add(rn);
      }

      for (final row in acc.values) {
        final prev = DateTime(row.date.year, row.date.month, row.date.day - 7);
        row.lastWeekKm = acc['${row.userId}|${prev.toIso8601String()}']?.km;
      }
      final rows = acc.values.where((r) => !r.date.isBefore(rangeStart)).toList()
        ..sort((a, b) {
          final s = a.salesperson.compareTo(b.salesperson);
          return s != 0 ? s : a.date.compareTo(b.date);
        });
      final straightDays = [
        for (final r in rows)
          if (r.straight)
            '${DateFormat('EEE d MMM').format(r.date)}${_selectedUserId == null ? ' (${r.salesperson})' : ''}'
      ];
      final grand = rows.fold<double>(0, (s, r) => s + r.km);
      final grandAb = rows.fold<double>(0, (s, r) => s + r.abandonedKm);
      final grandLw = rows.fold<double>(0, (s, r) => s + (r.lastWeekKm ?? 0));

      setState(() {
        _users = users;
        _rows = rows;
        _rate = rate;
        _allow = allow;
        _tripLines = tripLines.where((l) => !(l['day'] as DateTime).isBefore(rangeStart)).toList();
        _grandKm = grand;
        _grandLastWeekKm = grandLw;
        _grandAbandonedKm = grandAb;
        _abandonedCount = abCount;
        _straightDays = straightDays;
        _straightWhy = roadLegsLastFailure;
        _failReasons = roadLegsFailureReasons.toList()..sort();
        _abandonedLeftKm = abKm;
        _loading = false;
      });
    } catch (e) {
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _generatePdf() async {
    if (_straightDays.isNotEmpty) {
      // false = reload first, true = generate anyway, null = closed.
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Some distances are straight-line'),
          content: Text('Road distance could not be fetched for: ${_straightDays.join(', ')}.\n\n'
              'Those days are measured in a straight line, so the total can be lower than the road distance, '
              'and the claim would be recorded with that lower number. Reload to try again, or generate anyway.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Generate anyway')),
            ElevatedButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Reload')),
          ],
        ),
      );
      if (go == null || !mounted) return;
      if (go == false) { await _load(); return; }
    }
    if (!mounted) return;
    await withGenerating(context, () => _generatePdfRun());
  }

  Future<void> _generatePdfRun() async {
    try {
      final showSalesperson = _selectedUserId == null;
      final salespersonLabel = _selectedUserId == null
          ? 'All salespersons'
          : (_users.firstWhere((u) => u['id'] == _selectedUserId,
                  orElse: () => {'name': 'Salesperson'})['name'] as String);
      final periodLabel =
          '${DateFormat('d MMM y').format(_range!.start)} - ${DateFormat('d MMM y').format(_range!.end)}';
      final user = ref.read(currentUserProvider);
      final orgName = user?.orgName ?? 'Opstation';

      // Reimbursement doc: flag re-issues (same salesperson + range) DUPLICATE.
      String ymd(DateTime d) =>
          '${d.year.toString().padLeft(4, '0')}${d.month.toString().padLeft(2, '0')}${d.day.toString().padLeft(2, '0')}';
      final key =
          '${_selectedUserId ?? 'all'}|${ymd(_range!.start)}|${ymd(_range!.end)}';
      bool duplicate = false;
      // Admins' copies are not counted (they still see DUPLICATE if issued before).
      final isAdmin = user?.role == WebUserRole.admin || user?.role == WebUserRole.masterAdmin ||
          user?.role == WebUserRole.superAdmin;
      if (user?.orgId != null) {
        try {
          final res = await Supabase.instance.client
              .rpc('register_report_issue', params: {
            'p_org': user!.orgId,
            'p_type': 'combined_summary',
            'p_key': key,
            'p_by': user.id,
            'p_increment': !isAdmin, // admins only check, never count
          });
          duplicate = res == true;
        } catch (_) {}
      }

      final pdfRows = _rows
          .map((r) => CombinedSummaryRow(
                date: r.date,
                salesperson: r.salesperson,
                routes: r.routes.join(', ') +
                    (r.straight ? '  [STRAIGHT-LINE distance - road lookup unavailable, may be short]' : '') +
                    (r.abandonedKm > 0.005
                        ? '  [REVIEW: incl. ${r.abandonedKm.toStringAsFixed(2)} km from an abandoned trip — no visits]'
                        : ''),
                km: r.km,
                lastWeekKm: r.lastWeekKm,
              ))
          .toList();

      final bytes = await ReportPdfBuilder.buildCombinedTripSummary(
        orgName: orgName,
        periodLabel: periodLabel,
        salespersonLabel: salespersonLabel,
        showSalesperson: showSalesperson,
        rows: pdfRows,
        grandTotalKm: _grandKm,
        lastWeekTotalKm: _grandLastWeekKm,
        duplicate: false, // replaced by the "already generated" note (SQL 470)
        reimb: await _reimbForCombined(user?.orgId, key),
        trail: await logReportIssue(user?.orgId, 'combined_summary', key, counted: !isAdmin),
      );
      await outputPdf(bytes, 'Combined Trip Summary');
      if (reimbLastError != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            duration: const Duration(seconds: 8),
            content: Text('Paid / already-generated details could not be checked: $reimbLastError')));
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to generate PDF: $e')),
      );
    }
  }

  /// Reimbursement Approvals: every generation records the claim. One
  /// salesperson → one claim; "all" → one claim per salesperson (same key as
  /// generating them one by one, so nothing is doubled). Returns the stamp
  /// info for the PDF.
  Future<ReimbInfo?> _reimbForCombined(String? orgId, String key) async {
    if (_selectedUserId != null) {
      return reimbSubmit(
        orgId: orgId, type: 'combined_summary', key: key, claimantId: _selectedUserId,
        lines: _tripLines.where((l) => l['user'] == _selectedUserId).toList(), record: true,
      );
    }
    final users = {for (final l in _tripLines) '${l['user'] ?? ''}'}..remove('');
    for (final uid in users) {
      await reimbSubmit(
        orgId: orgId, type: 'combined_summary', key: key.replaceFirst('all|', '$uid|'), claimantId: uid,
        lines: _tripLines.where((l) => l['user'] == uid).toList(), record: true,
      );
    }
    return reimbSubmit(orgId: orgId, type: 'combined_summary', key: key, claimantId: null, lines: _tripLines, record: false);
  }

  @override
  Widget build(BuildContext context) {
    final showSalesperson = _selectedUserId == null;
    return Container(
      color: AppTheme.background,
      padding: EdgeInsets.all(MediaQuery.of(context).size.width < 700 ? 12 : 32),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Combined Trip Summary',
            style: TextStyle(fontSize: MediaQuery.of(context).size.width < 700 ? 20 : 28, fontWeight: FontWeight.w800)),
        const SizedBox(height: 4),
        const Text(
          'Multi-date distance sheet for expense reimbursement. Rate per km and total amount are left blank for finance.',
          style: TextStyle(fontSize: 13, color: AppTheme.textSecondary),
        ),
        const SizedBox(height: 20),
        Wrap(spacing: 12, runSpacing: 10, crossAxisAlignment: WrapCrossAlignment.center, children: [
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
                backgroundColor: Colors.white,
                foregroundColor: AppTheme.textPrimary),
            icon: const Icon(Icons.calendar_today, size: 16),
            label: Text(_range == null
                ? 'Select date range'
                : '${DateFormat('d MMM').format(_range!.start)} – ${DateFormat('d MMM').format(_range!.end)}'),
            onPressed: () async {
              final r = await showDateRangePicker(
                  context: context,
                  firstDate: DateTime(2024),
                  lastDate: DateTime.now(),
                  initialDateRange: _range);
              if (r != null) {
                setState(() => _range = r);
                _load();
              }
            },
          ),
          SalespersonPicker(
            users: _users,
            value: _selectedUserId,
            onChanged: (v) {
              setState(() => _selectedUserId = v);
              _load();
            },
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            decoration: BoxDecoration(
                color: AppTheme.primary.withOpacity(0.1),
                borderRadius: BorderRadius.circular(8)),
            child: Text('Total: ${_grandKm.toStringAsFixed(2)} km'
                '${_rate == null ? '' : '  ·  Rs ${NumberFormat('#,##0').format((_grandKm * _rate!).round())} @ Rs ${NumberFormat('#,##0.##').format(_rate)}/km'}'
                '${_allow == null ? '' : '  ·  allowance Rs ${NumberFormat('#,##0').format((_rows.length * _allow!).round())} (${_rows.length} days)'}'
                '${_rate == null || _allow == null ? '' : '  =  Rs ${NumberFormat('#,##0').format((_grandKm * _rate!).round() + (_rows.length * _allow!).round())}'}',
                style: const TextStyle(
                    fontWeight: FontWeight.w700, color: AppTheme.primary)),
          ),
          const SizedBox(width: 12),
          ElevatedButton.icon(
            icon: const Icon(Icons.picture_as_pdf_outlined, size: 18),
            label: const Text('Generate PDF'),
            onPressed: (_loading || _rows.isEmpty) ? null : _generatePdf,
          ),
        ]),
        const SizedBox(height: 8),
        Row(children: [
          Switch(
            value: _includeAbandoned,
            onChanged: _loading ? null : (v) { setState(() => _includeAbandoned = v); _load(); },
          ),
          Expanded(child: Text(
            _includeAbandoned
                ? 'Abandoned trips (no visits) included — marked for review'
                : _abandonedCount == 0
                    ? 'Abandoned trips (no visits) are left out'
                    : '$_abandonedCount abandoned trip${_abandonedCount == 1 ? '' : 's'} (no visits, '
                        '${_abandonedLeftKm.toStringAsFixed(1)} km) left out — switch on to include',
            style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary),
          )),
        ]),
        if (!_loading && _error == null && _straightDays.isNotEmpty) ...[
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
                color: const Color(0xFFFFF7ED),
                border: Border.all(color: const Color(0xFFFB923C)),
                borderRadius: BorderRadius.circular(8)),
            child: Row(children: [
              const Icon(Icons.warning_amber_rounded, size: 18, color: Color(0xFFC2410C)),
              const SizedBox(width: 8),
              Expanded(
                  child: Text(
                      'Straight-line distance used for ${_straightDays.length} day${_straightDays.length == 1 ? '' : 's'} '
                      '(road lookup unavailable${_straightWhy == 'daily_limit' ? ' — the daily Google road-distance limit was reached' : ''}${_failReasons.isEmpty ? '' : ' [${_failReasons.join(', ')}]'}): '
                      '${_straightDays.join(', ')}. These totals may be short — reload${_straightWhy == 'daily_limit' ? ' tomorrow or raise the limit' : ''} before generating.',
                      style: const TextStyle(fontSize: 12.5, color: Color(0xFF9A3412)))),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                  onPressed: _load, icon: const Icon(Icons.refresh, size: 16), label: const Text('Reload')),
            ]),
          ),
        ],
        const SizedBox(height: 8),
        if (_loading)
          const Expanded(child: Center(child: CircularProgressIndicator()))
        else if (_error != null)
          Expanded(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.error_outline,
                        color: Color(0xFFDC2626), size: 32),
                    const SizedBox(height: 12),
                    const Text('Could not load trips',
                        style:
                            TextStyle(fontWeight: FontWeight.w700, fontSize: 15)),
                    const SizedBox(height: 6),
                    SelectableText(_error!,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                            color: Color(0xFFDC2626), fontSize: 12)),
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: _load,
                      icon: const Icon(Icons.refresh, size: 16),
                      label: const Text('Retry'),
                    ),
                  ],
                ),
              ),
            ),
          )
        else
          Expanded(
            child: HScrollOnNarrow(
              minWidth: 960,
              child: Container(
                decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: AppTheme.border)),
                child: Column(children: [
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                    decoration: const BoxDecoration(
                        color: AppTheme.background,
                        borderRadius:
                            BorderRadius.vertical(top: Radius.circular(12))),
                    child: Row(children: [
                      const Expanded(
                          flex: 2,
                          child: Text('Date',
                              style: TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13,
                                  color: AppTheme.textSecondary))),
                      if (showSalesperson)
                        const Expanded(
                            flex: 2,
                            child: Text('Salesperson',
                                style: TextStyle(
                                    fontWeight: FontWeight.w600,
                                    fontSize: 13,
                                    color: AppTheme.textSecondary))),
                      const Expanded(
                          flex: 3,
                          child: Text('Route(s)',
                              style: TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13,
                                  color: AppTheme.textSecondary))),
                      const Expanded(
                          flex: 2,
                          child: Text('Last week (km)',
                              textAlign: TextAlign.right,
                              style: TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13,
                                  color: AppTheme.textSecondary))),
                      const Expanded(
                          flex: 2,
                          child: Text('Distance (km)',
                              textAlign: TextAlign.right,
                              style: TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13,
                                  color: AppTheme.textSecondary))),
                    ]),
                  ),
                  const Divider(height: 1),
                  Expanded(
                    child: _rows.isEmpty
                        ? const Center(
                            child: Text('No trips found for selected filters',
                                style:
                                    TextStyle(color: AppTheme.textSecondary)))
                        : ListView.separated(
                            itemCount: _rows.length,
                            separatorBuilder: (_, __) =>
                                const Divider(height: 1),
                            itemBuilder: (_, i) {
                              final r = _rows[i];
                              return Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 20, vertical: 12),
                                child: Row(children: [
                                  Expanded(
                                      flex: 2,
                                      child: Text(
                                          DateFormat('EEE, d MMM y')
                                              .format(r.date),
                                          style: const TextStyle(fontSize: 13))),
                                  if (showSalesperson)
                                    Expanded(
                                        flex: 2,
                                        child: Text(r.salesperson,
                                            style: const TextStyle(
                                                fontWeight: FontWeight.w600,
                                                fontSize: 13))),
                                  Expanded(
                                      flex: 3,
                                      child: Text(r.routes.join(', '),
                                          style: const TextStyle(fontSize: 13))),
                                  Expanded(
                                      flex: 2,
                                      child: Text(
                                          r.lastWeekKm == null ? '–' : r.lastWeekKm!.toStringAsFixed(2),
                                          textAlign: TextAlign.right,
                                          style: const TextStyle(
                                              fontSize: 13,
                                              color: AppTheme.textSecondary))),
                                  Expanded(
                                      flex: 2,
                                      child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.end,
                                          children: [
                                            Text(r.km.toStringAsFixed(2),
                                                textAlign: TextAlign.right,
                                                style: const TextStyle(
                                                    fontWeight: FontWeight.w700)),
                                            if (_rate != null)
                                              Text('Rs ${NumberFormat('#,##0').format((r.km * _rate!).round())}',
                                                  textAlign: TextAlign.right,
                                                  style: const TextStyle(fontSize: 10.5, color: AppTheme.textSecondary)),
                                            if (r.abandonedKm > 0.005)
                                              Tooltip(
                                                message: 'A route was started and ended with no visits '
                                                    '(and not restarted). The distance is counted — '
                                                    'review before approving reimbursement.',
                                                child: Row(mainAxisSize: MainAxisSize.min, children: [
                                                  Icon(Icons.flag_outlined,
                                                      size: 13, color: Colors.orange.shade800),
                                                  const SizedBox(width: 3),
                                                  Text('incl. ${r.abandonedKm.toStringAsFixed(2)} km abandoned — review',
                                                      style: TextStyle(
                                                          fontSize: 10.5,
                                                          fontWeight: FontWeight.w600,
                                                          color: Colors.orange.shade800)),
                                                ]),
                                              ),
                                          ])),
                                ]),
                              );
                            },
                          ),
                  ),
                  const Divider(height: 1),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                    decoration: const BoxDecoration(
                        color: AppTheme.background,
                        borderRadius:
                            BorderRadius.vertical(bottom: Radius.circular(12))),
                    child: Row(children: [
                      const Expanded(
                          flex: 2,
                          child: Text('GRAND TOTAL',
                              style: TextStyle(
                                  fontWeight: FontWeight.w800, fontSize: 13))),
                      if (showSalesperson) const Expanded(flex: 2, child: Text('')),
                      const Expanded(flex: 3, child: Text('')),
                      Expanded(
                          flex: 2,
                          child: Text('${_grandLastWeekKm.toStringAsFixed(2)} km',
                              textAlign: TextAlign.right,
                              style: const TextStyle(
                                  fontWeight: FontWeight.w700,
                                  color: AppTheme.textSecondary))),
                      Expanded(
                          flex: 2,
                          child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                            Text('${_grandKm.toStringAsFixed(2)} km',
                                textAlign: TextAlign.right,
                                style: const TextStyle(
                                    fontWeight: FontWeight.w800,
                                    color: AppTheme.primary)),
                            if (_rate != null)
                              Text('Rs ${NumberFormat('#,##0').format((_grandKm * _rate!).round())}',
                                  textAlign: TextAlign.right,
                                  style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: AppTheme.textPrimary)),
                            if (_grandAbandonedKm > 0.005)
                              Text('incl. ${_grandAbandonedKm.toStringAsFixed(2)} km to review',
                                  style: TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w600,
                                      color: Colors.orange.shade800)),
                          ])),
                    ]),
                  ),
                ]),
              ),
            ),
          ),
      ]),
    );
  }
}
