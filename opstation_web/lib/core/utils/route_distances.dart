import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:supabase_flutter/supabase_flutter.dart';

import 'pending_lookups.dart';

/// What the server returns for the legs of a route; replaced in tests.
@visibleForTesting
Future<dynamic> Function(String orgId, List<List<double>> points)? roadLegsInvoker;

final Map<String, List<double>> _legCache = {};

/// Why the last server lookup gave no road distance ('daily_limit', 'google_failed', 'timeout', ...);
/// null until one fails. Lets a screen skip pointless retries (a reached daily limit will not clear).
String? roadLegsLastFailure;

/// Every distinct reason a lookup failed since [resetRoadLegsFailure] (shown to help find the cause).
final Set<String> roadLegsFailureReasons = {};
void resetRoadLegsFailure() {
  roadLegsLastFailure = null;
  roadLegsFailureReasons.clear();
}
final _legInflight = PendingLookups<List<double>?>();

@visibleForTesting
void clearRoadLegsCache() {
  _legCache.clear();
}

/// Road distance (km) for each leg between consecutive [points] (lat, lng),
/// from the `route-distances` server function (Google Directions, saved per
/// trip). Null when it isn't available — the caller then uses straight lines.
///
/// The answer is remembered for this session: printing the same report again (or two reports that
/// share a route) does not ask the server again. A failed or unavailable answer is not remembered,
/// so the next print tries again.
Future<List<double>?> roadLegsKm(String? orgId, List<List<double>> points) {
  if (orgId == null || orgId.isEmpty || points.length < 2) return Future.value(null);
  final key = '$orgId|${[for (final p in points) '${p[0].toStringAsFixed(5)},${p[1].toStringAsFixed(5)}'].join(';')}';
  final hit = _legCache[key];
  if (hit != null) return Future.value(List<double>.of(hit));
  final job = _legInflight.run(key, () => _fetch(orgId, points).then((r) {
        if (r != null) {
          if (_legCache.length >= 3000) _legCache.remove(_legCache.keys.first);
          _legCache[key] = r;
        }
        return r;
      }));
  return job.then((r) => r == null ? null : List<double>.of(r));
}

Future<List<double>?> _fetch(String orgId, List<List<double>> points) async {
  try {
    final invoker = roadLegsInvoker;
    final dynamic data;
    if (invoker != null) {
      data = await invoker(orgId, points);
    } else {
      final res = await Supabase.instance.client.functions
          .invoke('route-distances', body: {'orgId': orgId, 'points': points})
          .timeout(const Duration(seconds: 45));
      data = res.data;
    }
    if (data is Map && data['legs'] is List) {
      final legs = [for (final e in data['legs'] as List) (e as num).toDouble()];
      if (legs.length == points.length - 1) return legs;
    } else if (data is Map) {
      roadLegsLastFailure = '${data['reason'] ?? 'no_legs'}';
      roadLegsFailureReasons.add(roadLegsLastFailure!);
    }
  } catch (_) {
    roadLegsLastFailure = 'error';
    roadLegsFailureReasons.add('error');
  }
  return null;
}

String _jsNum(double v) {
  // Same text the server builds from a rounded coordinate (JavaScript number formatting).
  final r = (v * 1e5).round() / 1e5;
  var s = r.toString();
  if (s.endsWith('.0')) s = s.substring(0, s.length - 2);
  return s;
}

String _serverKey(List<List<double>> pts) =>
    crypto.sha256.convert(utf8.encode(pts.map((p) => '${_jsNum(p[0])},${_jsNum(p[1])}').join(';'))).toString();

/// Reads the already-saved road distances of MANY trips in one request (SQL 496) and puts them in
/// the session memory, so the per-trip [roadLegsKm] calls that follow answer at once instead of
/// each one calling the server function. Anything missing (or if SQL 496 is not run yet) is simply
/// asked the normal way afterwards.
Future<void> prefetchRoadLegs(String? orgId, List<List<List<double>>> pointSets) async {
  if (orgId == null || orgId.isEmpty) return;
  final want = <String, List<List<double>>>{};
  for (final pts in pointSets) {
    if (pts.length < 2) continue;
    final local = '$orgId|${[for (final p in pts) '${p[0].toStringAsFixed(5)},${p[1].toStringAsFixed(5)}'].join(';')}';
    if (_legCache.containsKey(local)) continue;
    want[_serverKey(pts)] = pts;
  }
  if (want.isEmpty) return;
  try {
    final keys = want.keys.toList();
    final parts = await Future.wait([
      for (var i = 0; i < keys.length; i += 200)
        (() async => await Supabase.instance.client.rpc('route_distance_cached_many', params: {
              'p_org': orgId,
              'p_keys': keys.sublist(i, i + 200 > keys.length ? keys.length : i + 200),
            }))(),
    ]);
    for (final part in parts) {
      for (final row in (part as List)) {
        final pts = want['${row['points_key']}'];
        final raw = row['legs'];
        if (pts == null || raw is! List) continue;
        final legs = [for (final e in raw) (e as num).toDouble()];
        if (legs.length != pts.length - 1) continue;
        final local = '$orgId|${[for (final p in pts) '${p[0].toStringAsFixed(5)},${p[1].toStringAsFixed(5)}'].join(';')}';
        _legCache[local] = legs;
      }
    }
  } catch (_) {}
}
