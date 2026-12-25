import 'dart:math';

import '../../auth/providers/auth_controller.dart';
import '../../../core/services/route_distance_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/config/maps_config.dart';
import '../../../core/database/app_database_provider.dart';
import '../../../core/utils/free_visits.dart';
import '../../../core/services/google_directions_service.dart';
import '../../salesperson/models/trip.dart';
import 'nominatim_client.dart';

/// Name/code for a visited customer that isn't in the trip's route snapshot.
class ReportCustomerRef {
  final String code;
  final String name;
  const ReportCustomerRef({required this.code, required this.name});
}

/// Pre-computed data for a trip report: addresses, leg distances, totals.
class TripReportContext {
  final Trip trip;
  final String? startAddress;
  final String? endAddress;

  /// Customers that were visited but are NOT in `trip.stopSnapshot`, looked up
  /// from the local customers table. The PDF resolves names from the route
  /// snapshot, which only holds the stops planned when the trip started — so a
  /// visit outside the planned route, or a snapshot that synced incompletely
  /// onto an admin's device, rendered as a blank dash. This is the fallback.
  final Map<String, ReportCustomerRef> extraCustomers;

  /// Verified visits in timestamp order (including visits marked on the Free
  /// Route without a customer: customerId is '' for those).
  final List<Visit> orderedVerifiedVisits;

  /// Place name of each such visit (visit id → "Gulberg Market, Lahore").
  final Map<String, String> freePlaceNames;

  /// Road distance in km for each leg:
  ///   start→visit[0], visit[0]→visit[1], …
  /// Google Directions when available, Haversine fallback otherwise.
  final List<double> distanceKm;

  final double returnDistanceKm;
  final double totalDistanceKm;

  /// True = Google Directions provided distances. False = all Haversine.
  final bool usedGoogle;

  /// Kept for backward-compat with PDF footer note.
  bool get usedOsrm => false;

  const TripReportContext({
    required this.trip,
    required this.startAddress,
    this.extraCustomers = const {},
    required this.endAddress,
    required this.orderedVerifiedVisits,
    this.freePlaceNames = const {},
    required this.distanceKm,
    required this.returnDistanceKm,
    required this.totalDistanceKm,
    required this.usedGoogle,
  });
}

class ReportContextBuilder {
  final Ref _ref;
  ReportContextBuilder(this._ref);

  /// A finished trip whose end location never reached this phone (closed by the 10 PM cut-off, or ended
  /// elsewhere) used to print "No GPS" and leave the return leg — and its reimbursement km — out, while the web
  /// report (which reads the server) included it. Fill the end point from the server, and for a cut-off close
  /// with none anywhere, from the start point (the same rule the server uses).
  Future<Trip> _withEndPoint(Trip trip) async {
    if (trip.endedAt == null || (trip.endLat != null && trip.endLng != null)) return trip;
    try {
      final r = await Supabase.instance.client
          .from('trips').select('end_lat, end_lng').eq('id', trip.id).maybeSingle();
      final la = (r?['end_lat'] as num?)?.toDouble();
      final ln = (r?['end_lng'] as num?)?.toDouble();
      if (la != null && ln != null) return trip.copyWith(endLat: la, endLng: ln);
    } catch (_) {/* offline: fall through */}
    if (trip.closeReason == TripCloseReason.cutoff && trip.startLat != null && trip.startLng != null) {
      return trip.copyWith(endLat: trip.startLat, endLng: trip.startLng);
    }
    return trip;
  }

  Future<TripReportContext> build(Trip trip0) async {
    final trip = await _withEndPoint(trip0);
    final nomi = _ref.read(nominatimClientProvider);

    // 0. Resolve customers that were visited but aren't in the route snapshot.
    //    Without this the PDF prints a dash for them — which is what produced
    //    reports where most of the customer column was blank.
    final snapshotIds = trip.stopSnapshot.map((c) => c.id).toSet();
    final missingIds = <String>{
      for (final v in trip.visits)
        if (!snapshotIds.contains(v.customerId)) v.customerId,
    };
    final extras = <String, ReportCustomerRef>{};
    if (missingIds.isNotEmpty) {
      try {
        final db = _ref.read(appDatabaseProvider);
        final rows = await (db.select(db.customers)
              ..where((c) => c.id.isIn(missingIds.toList())))
            .get();
        for (final r in rows) {
          extras[r.id] = ReportCustomerRef(code: r.code, name: r.shopName);
        }
      } catch (_) {
        // Best-effort: an empty map just means we fall back to the code.
      }
    }

    // 1. Addresses — parallelised, best-effort.
    String? startAddr;
    String? endAddr;
    await Future.wait([
      if (trip.startLat != null && trip.startLng != null)
        () async {
          startAddr =
              await nomi.reverseGeocode(trip.startLat!, trip.startLng!);
        }(),
      if (trip.endLat != null && trip.endLng != null)
        () async {
          endAddr = await nomi.reverseGeocode(trip.endLat!, trip.endLng!);
        }(),
    ]);

    // 1b. Visits marked on the Free Route without a customer: part of the trip's
    //     visit sequence, listed by place name. Names still missing are looked up
    //     now (OpenStreetMap, throttled); without one the GPS point is shown.
    final freeVisits = <Visit>[];
    final freeNames = <String, String>{};
    try {
      final db = _ref.read(appDatabaseProvider);
      await FreeVisits.fillPlaces(db, (a, b) => nomi.reverseGeocode(a, b), max: 8, tripId: trip.id);
      for (final r in await FreeVisits.forTrip(db, trip.id)) {
        final lat = (r['lat'] as num?)?.toDouble();
        final lng = (r['lng'] as num?)?.toDouble();
        final ts = (r['ts'] as num?)?.toInt();
        if (lat == null || lng == null || ts == null) continue;
        final id = '${r['id']}';
        freeVisits.add(Visit(
          id: id,
          customerId: '',
          status: VisitStatus.verified,
          timestamp: DateTime.fromMillisecondsSinceEpoch(ts),
          capturedLat: lat,
          capturedLng: lng,
          accuracyMeters: (r['acc'] as num?)?.toDouble(),
          skipReason: FreeVisits.marker,
          userId: '${r['user_id'] ?? ''}',
          userName: '${r['user_name'] ?? ''}',
          userRole: '${r['user_role'] ?? ''}',
        ));
        final p = (r['place'] as String?)?.trim();
        if (p != null && p.isNotEmpty) freeNames[id] = p;
      }
    } catch (_) {}

    // 2. Ordered verified visits with GPS.
    final ordered = [
      for (final v in trip.visits)
        if (v.status == VisitStatus.verified &&
            v.capturedLat != null &&
            v.capturedLng != null)
          v,
      ...freeVisits,
    ]..sort((a, b) => a.timestamp.compareTo(b.timestamp));

    // 3. Full point sequence for Google: [start?, visit0..N, end?]
    final hasStart = trip.startLat != null && trip.startLng != null;
    final hasEnd = trip.endLat != null && trip.endLng != null;

    final allPoints = <DirectionsPoint>[
      if (hasStart) DirectionsPoint(trip.startLat!, trip.startLng!),
      for (final v in ordered) DirectionsPoint(v.capturedLat!, v.capturedLng!),
      if (hasEnd) DirectionsPoint(trip.endLat!, trip.endLng!),
    ];

    // 4. Try Google Directions (single call for all legs).
    bool usedGoogle = false;
    List<double>? googleLegs;
    if (allPoints.length >= 2) {
      // Server first (saved per trip, same as the web), then Google directly.
      final orgId = _ref.read(authControllerProvider).valueOrNull?.organizationId;
      googleLegs = await serverRoadLegsKm(orgId, allPoints);
      if (googleLegs == null) {
        // One failed answer (weak signal, a timeout) used to turn the whole day into straight lines.
        await Future.delayed(const Duration(milliseconds: 1500));
        googleLegs = await serverRoadLegsKm(orgId, allPoints);
      }
      if (googleLegs == null && MapsConfig.hasKey) {
        googleLegs = await GoogleDirectionsService.getLegsKm(allPoints);
      }
      if (googleLegs != null) usedGoogle = true;
    }

    // 5. Map leg distances to ordered visits.
    // allPoints[0] = start (if hasStart), then visits, then end (if hasEnd).
    // googleLegs[i] = distance from allPoints[i] to allPoints[i+1].
    final startOffset = hasStart ? 1 : 0;
    final distances = <double>[];

    for (int i = 0; i < ordered.length; i++) {
      final allIdx = startOffset + i;
      final prevIdx = allIdx - 1;
      if (prevIdx < 0) {
        distances.add(0);
        continue;
      }
      if (googleLegs != null && prevIdx < googleLegs.length) {
        distances.add(googleLegs[prevIdx]);
      } else {
        final prev = allPoints[prevIdx];
        final cur = allPoints[allIdx];
        distances.add(_haversineKm(prev.lat, prev.lng, cur.lat, cur.lng));
      }
    }

    // 6. Return leg: last visit → trip end.
    double returnKm = 0;
    if (hasEnd && allPoints.length >= 2) {
      final returnLegIdx = allPoints.length - 2;
      if (googleLegs != null && returnLegIdx < googleLegs.length) {
        returnKm = googleLegs[returnLegIdx];
      } else if (ordered.isNotEmpty) {
        final last = ordered.last;
        returnKm = _haversineKm(
            last.capturedLat!, last.capturedLng!,
            trip.endLat!, trip.endLng!);
      }
    }

    final total = distances.fold<double>(0, (s, d) => s + d) + returnKm;

    return TripReportContext(
      trip: trip,
      extraCustomers: extras,
      startAddress: startAddr,
      endAddress: endAddr,
      orderedVerifiedVisits: ordered,
      freePlaceNames: freeNames,
      distanceKm: distances,
      returnDistanceKm: returnKm,
      totalDistanceKm: total,
      usedGoogle: usedGoogle,
    );
  }

  double _haversineKm(double lat1, double lng1, double lat2, double lng2) {
    const earthKm = 6371.0;
    final dLat = _rad(lat2 - lat1);
    final dLng = _rad(lng2 - lng1);
    final a = (sin(dLat / 2) * sin(dLat / 2)) +
        cos(_rad(lat1)) * cos(_rad(lat2)) *
            (sin(dLng / 2) * sin(dLng / 2));
    final c = 2 * atan2(sqrt(a), sqrt(1 - a));
    return earthKm * c;
  }

  double _rad(double deg) => deg * (pi / 180.0);
}

final reportContextBuilderProvider =
    Provider<ReportContextBuilder>((ref) => ReportContextBuilder(ref));
