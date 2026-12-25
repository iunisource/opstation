import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthUser;
import '../../../core/database/app_database_provider.dart';
import '../../../core/utils/customer_locations.dart';
import 'package:printing/printing.dart';

import '../../admin_settings/providers/org_settings_controller.dart';
import '../../auth/models/auth_user.dart';
import '../../auth/models/user_role.dart';
import '../../auth/providers/auth_controller.dart';
import '../../salesperson/models/trip.dart';
import '../pdf/report_pdf_builder.dart';
import 'reimb.dart';
import '../services/coverage_context_builder.dart';
import '../services/report_context_builder.dart';

enum ReportKind { visit, summary }

extension ReportKindX on ReportKind {
  String get title {
    switch (this) {
      case ReportKind.visit:
        return 'Market Visit Report';
      case ReportKind.summary:
        return 'Trip Summary';
    }
  }

  String filename(Trip trip) {
    final slug = trip.routeName
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '_')
        .replaceAll(RegExp(r'^_|_$'), '');
    final prefix = this == ReportKind.visit ? 'visit' : 'summary';
    final date = trip.startedAt;
    final ds =
        '${date.year.toString().padLeft(4, '0')}${date.month.toString().padLeft(2, '0')}${date.day.toString().padLeft(2, '0')}';
    return '${prefix}_${slug}_$ds.pdf';
  }
}

class ReportService {
  final Ref _ref;
  ReportService(this._ref);

  /// Register (claim=true) or check (claim=false) that a reimbursement report
  /// has been issued. Returns true when it was already issued before — i.e.
  /// this generation is a DUPLICATE and should be watermarked. Best-effort:
  /// any failure (offline, no org) returns false so the report still prints.
  bool get isAdminActor {
    final role = _ref.read(authControllerProvider).valueOrNull?.role;
    return role == UserRole.admin || role == UserRole.masterAdmin || role == UserRole.superAdmin;
  }

  /// Record this generation (SQL 413) and return the trail "Name date, …"
  /// for a DUPLICATE copy's footer. Never throws.
  Future<List<String>> logReportIssue({
    required String type,
    required String key,
    required String? orgId,
  }) async {
    if (orgId == null) return const [];
    try {
      final r = await Supabase.instance.client.rpc('report_issue_log', params: {
        'p_org': orgId, 'p_type': type, 'p_key': key, 'p_counted': !isAdminActor,
      });
      final fmt = DateFormat('d MMM yyyy, h:mm a');
      return [
        for (final e in (r as List? ?? const []))
          () {
            final at = DateTime.tryParse('${e['at'] ?? ''}')?.toLocal();
            final role = '${e['role'] ?? ''}';
            final admin = role == 'admin' || role == 'masterAdmin' || role == 'superAdmin';
            return '${e['name'] ?? 'Unknown'}${admin ? ' (admin)' : ''} ${at == null ? '' : fmt.format(at)}'.trim();
          }(),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<bool> registerReportIssue({
    required String type,
    required String key,
    required String? orgId,
    required String? by,
    required bool claim,
  }) async {
    if (orgId == null) return false;
    // Admins' copies are not counted: they only CHECK whether it was already
    // issued (and still see DUPLICATE if so).
    if (isAdminActor) claim = false;
    try {
      final res = await Supabase.instance.client.rpc(
        'register_report_issue',
        params: {
          'p_org': orgId,
          'p_type': type,
          'p_key': key,
          'p_by': by,
          'p_increment': claim,
        },
      );
      return res == true;
    } catch (_) {
      return false;
    }
  }

  Future<Uint8List> buildBytes({
    required ReportKind kind,
    required Trip trip,
    required AuthUser? actor,
    bool claim = false,
  }) async {
    // Pre-compute addresses + road distances. This can hit the network
    // via OSRM + Nominatim; both have graceful fallbacks baked in.
    final ctx = await _ref.read(reportContextBuilderProvider).build(trip);
    final settings = await _ref.read(orgSettingsProvider.future);
    String orgName = actor?.organizationName ?? '';
    if (orgName.isEmpty && actor?.organizationId != null) {
      try {
        final db = _ref.read(appDatabaseProvider);
        final orgRow = await (db.select(db.orgs)
              ..where((o) => o.id.equals(actor!.organizationId!)))
            .getSingleOrNull();
        orgName = orgRow?.name ?? 'Opstation';
      } catch (_) {
        orgName = 'Opstation';
      }
    }
    if (orgName.isEmpty) orgName = 'Opstation';

    // Trip Summary is a reimbursement doc: flag re-issues with a DUPLICATE
    // watermark. Visit Report is operational, so it isn't tracked.
    final duplicate = kind == ReportKind.summary
        ? await registerReportIssue(
            type: 'trip_summary',
            key: trip.id,
            orgId: actor?.organizationId,
            by: actor?.id,
            claim: claim,
          )
        : false;
    // A real issue (or an admin's look) is recorded for the trail.
    final trail = kind == ReportKind.summary && (claim || isAdminActor)
        ? await logReportIssue(type: 'trip_summary', key: trip.id, orgId: actor?.organizationId)
        : const <String>[];

    // Reimbursement Approvals (SQL 466): a shared summary becomes a claim;
    // the PDF shows the rate and a FULLY / PARTLY PAID stamp.
    final reimb = kind == ReportKind.summary
        ? await reimbSubmit(
            orgId: actor?.organizationId,
            type: 'trip_summary',
            key: trip.id,
            claimantId: trip.userId,
            lines: [
              {
                'trip': trip.id,
                'day': trip.startedAt.toLocal(),
                'km': ctx.totalDistanceKm,
                'straight': !ctx.usedGoogle &&
                    ((trip.startLat != null && trip.startLng != null ? 1 : 0) +
                            ctx.orderedVerifiedVisits.length +
                            (ctx.trip.endLat != null && ctx.trip.endLng != null ? 1 : 0)) >= 2,
              },
            ],
            record: claim && !isAdminActor,
          )
        : null;

    // Extra customer locations (for "Shop (Godown)" in the visit report).
    try {
      await CustomerLocations.ensureLoaded(_ref.read(appDatabaseProvider));
    } catch (_) {}
    final bytes = switch (kind) {
      ReportKind.visit => await ReportPdfBuilder.buildVisitReport(
          ctx: ctx,
          orgName: orgName,
        ),
      ReportKind.summary => await ReportPdfBuilder.buildTripSummary(
          ctx: ctx,
          orgName: orgName,
          duplicate: duplicate,
          trail: trail,
          reimb: reimb,
        ),
    };
    settings.toString(); // reserved
    return Uint8List.fromList(bytes);
  }

  Future<void> share({
    required ReportKind kind,
    required Trip trip,
    required AuthUser? actor,
  }) async {
    // Share is the deliverable — claim the issue (marks re-issues DUPLICATE).
    final bytes =
        await buildBytes(kind: kind, trip: trip, actor: actor, claim: true);
    try {
      await Printing.sharePdf(bytes: bytes, filename: kind.filename(trip));
    } on PlatformException {
      // Emulator / platform w/o share — swallow. Caller can offer preview.
    }
  }

  Future<void> preview({
    required ReportKind kind,
    required Trip trip,
    required AuthUser? actor,
  }) async {
    // Preview is read-only: it reflects DUPLICATE status but never claims it.
    await Printing.layoutPdf(
      onLayout: (_) => buildBytes(kind: kind, trip: trip, actor: actor),
      name: kind.filename(trip),
    );
  }

  // ---- Coverage Report ------------------------------------------------

  Future<Uint8List> buildCoverageBytes({
    required DateTime from,
    required DateTime to,
    required AuthUser? actor,
    String? routeIdFilter,
    String? userIdFilter,
  }) async {
    final ctx = await _ref.read(coverageContextBuilderProvider).build(
          from: from,
          to: to,
          routeIdFilter: routeIdFilter,
          userIdFilter: userIdFilter,
        );
    String orgName = actor?.organizationName ?? '';
    if (orgName.isEmpty && actor?.organizationId != null) {
      try {
        final db = _ref.read(appDatabaseProvider);
        final orgRow = await (db.select(db.orgs)
              ..where((o) => o.id.equals(actor!.organizationId!)))
            .getSingleOrNull();
        orgName = orgRow?.name ?? 'Opstation';
      } catch (_) {
        orgName = 'Opstation';
      }
    }
    if (orgName.isEmpty) orgName = 'Opstation';
    final bytes = await ReportPdfBuilder.buildCoverageReport(
      ctx: ctx,
      orgName: orgName,
    );
    return Uint8List.fromList(bytes);
  }

  String _coverageFilename(DateTime from, DateTime to) {
    String ymd(DateTime d) =>
        '${d.year.toString().padLeft(4, '0')}${d.month.toString().padLeft(2, '0')}${d.day.toString().padLeft(2, '0')}';
    return 'coverage_${ymd(from)}_${ymd(to)}.pdf';
  }

  Future<void> shareCoverage({
    required DateTime from,
    required DateTime to,
    required AuthUser? actor,
    String? routeIdFilter,
    String? userIdFilter,
  }) async {
    final bytes = await buildCoverageBytes(
      from: from,
      to: to,
      actor: actor,
      routeIdFilter: routeIdFilter,
      userIdFilter: userIdFilter,
    );
    try {
      await Printing.sharePdf(
        bytes: bytes,
        filename: _coverageFilename(from, to),
      );
    } on PlatformException {
      // swallow
    }
  }

  Future<void> previewCoverage({
    required DateTime from,
    required DateTime to,
    required AuthUser? actor,
    String? routeIdFilter,
    String? userIdFilter,
  }) async {
    await Printing.layoutPdf(
      onLayout: (_) => buildCoverageBytes(
        from: from,
        to: to,
        actor: actor,
        routeIdFilter: routeIdFilter,
        userIdFilter: userIdFilter,
      ),
      name: _coverageFilename(from, to),
    );
  }

  // ---- Combined Trip Summary (multi-date reimbursement) ---------------

  /// Build the combined, distance-only reimbursement summary. [trips] must
  /// already be filtered to the chosen range/salesperson; [userNames] maps a
  /// userId to a display name. Distances are computed per trip (same figures
  /// as the single-trip Trip Summary) and aggregated by (salesperson, date).
  Future<Uint8List> buildCombinedSummaryBytes({
    required List<Trip> trips,
    /// Trips from the week before (same salespersons / route filter) — for
    /// the "Last week" column: same salesperson, same weekday, 7 days earlier.
    List<Trip> lastWeekTrips = const [],
    required Map<String, String> userNames,
    required bool showSalesperson,
    required String periodLabel,
    required String salespersonLabel,
    required AuthUser? actor,
    bool duplicate = false,
    List<String> trail = const [],
    /// Reimbursement Approvals (SQL 466): the issue key, the salesperson
    /// (null = several → not recorded) and whether this is a real issue.
    String? reimbKey,
    String? claimantId,
    bool reimbRecord = false,
  }) async {
    final builder = _ref.read(reportContextBuilderProvider);
    final ctxs = await Future.wait(trips.map((t) => builder.build(t)));

    bool usedGoogle = false;
    final acc = <String, _CombinedAcc>{};
    for (var i = 0; i < trips.length; i++) {
      final t = trips[i];
      final ctx = ctxs[i];
      usedGoogle = usedGoogle || ctx.usedGoogle;
      final d = DateTime(t.startedAt.year, t.startedAt.month, t.startedAt.day);
      final key = '${t.userId}|${d.toIso8601String()}';
      final a = acc.putIfAbsent(
        key,
        () => _CombinedAcc(
          date: d,
          salesperson: userNames[t.userId] ?? t.userName,
        ),
      );
      a.km += ctx.totalDistanceKm;
      if (t.routeName.trim().isNotEmpty) a.routes.add(t.routeName.trim());
    }

    // Last week's distance per (salesperson, day).
    final prevKm = <String, double>{};
    if (lastWeekTrips.isNotEmpty) {
      final pctx = await Future.wait(lastWeekTrips.map((t) => builder.build(t)));
      for (var i = 0; i < lastWeekTrips.length; i++) {
        final t = lastWeekTrips[i];
        final d = DateTime(t.startedAt.year, t.startedAt.month, t.startedAt.day);
        final key = '${t.userId}|${d.toIso8601String()}';
        prevKm[key] = (prevKm[key] ?? 0) + pctx[i].totalDistanceKm;
      }
    }

    final rows = acc.entries
        .map((e) {
          final a = e.value;
          final uid = e.key.split('|').first;
          final lw = DateTime(a.date.year, a.date.month, a.date.day - 7);
          return CombinedSummaryRow(
              date: a.date,
              salesperson: a.salesperson,
              routes: a.routes.join(', '),
              km: a.km,
              lastWeekKm: prevKm['$uid|${lw.toIso8601String()}'],
            );
        })
        .toList()
      ..sort((x, y) {
        final s = x.salesperson.compareTo(y.salesperson);
        return s != 0 ? s : x.date.compareTo(y.date);
      });

    final grand = rows.fold<double>(0, (s, r) => s + r.km);

    String orgName = actor?.organizationName ?? '';
    if (orgName.isEmpty && actor?.organizationId != null) {
      try {
        final db = _ref.read(appDatabaseProvider);
        final orgRow = await (db.select(db.orgs)
              ..where((o) => o.id.equals(actor!.organizationId!)))
            .getSingleOrNull();
        orgName = orgRow?.name ?? 'Opstation';
      } catch (_) {
        orgName = 'Opstation';
      }
    }
    if (orgName.isEmpty) orgName = 'Opstation';

    final reimb = reimbKey == null
        ? null
        : await reimbSubmit(
            orgId: actor?.organizationId,
            type: 'combined_summary',
            key: reimbKey,
            claimantId: claimantId,
            lines: [
              for (var i = 0; i < trips.length; i++)
                if (claimantId == null || trips[i].userId == claimantId)
                  {
                    'trip': trips[i].id,
                    'day': trips[i].startedAt.toLocal(),
                    'km': ctxs[i].totalDistanceKm,
                    // Road distance was unavailable: this day was measured in a straight line (Approvals warns).
                    'straight': !ctxs[i].usedGoogle &&
                        ((trips[i].startLat != null && trips[i].startLng != null ? 1 : 0) +
                                ctxs[i].orderedVerifiedVisits.length +
                                (ctxs[i].trip.endLat != null && ctxs[i].trip.endLng != null ? 1 : 0)) >= 2,
                  },
            ],
            record: reimbRecord && claimantId != null && !isAdminActor,
          );

    final bytes = await ReportPdfBuilder.buildCombinedTripSummary(
      orgName: orgName,
      periodLabel: periodLabel,
      salespersonLabel: salespersonLabel,
      showSalesperson: showSalesperson,
      rows: rows,
      grandTotalKm: grand,
      usedGoogle: usedGoogle,
      duplicate: duplicate,
      trail: trail,
      reimb: reimb,
    );
    return Uint8List.fromList(bytes);
  }
}

/// Per-(salesperson, date) accumulator for the combined summary.
class _CombinedAcc {
  final DateTime date;
  final String salesperson;
  final Set<String> routes = {};
  double km = 0;
  _CombinedAcc({required this.date, required this.salesperson});
}

final reportServiceProvider = Provider<ReportService>((ref) {
  return ReportService(ref);
});
