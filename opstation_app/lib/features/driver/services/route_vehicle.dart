import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/database/app_database.dart';
import '../../../core/database/app_database_provider.dart';
import '../../auth/providers/auth_controller.dart';
import 'vehicle_issue_service.dart';

/// The vehicle a route was driven with (shown as a small tag on the route rows).
///
/// It is saved on the phone the moment the route starts (works without signal): the scanned
/// vehicle, else the vehicle the driver is on at that moment. Once saved it never changes. The
/// server keeps its own copy (SQL 552, filled when the route starts, and filled in for old routes);
/// a route that has no copy on this phone takes the server's.
class RouteVehicle {
  static String _key(String deliveryId) => 'route.veh.$deliveryId';

  /// Saves the vehicle for a route that just started. Does nothing when one is already saved.
  static Future<void> stamp(
    AppDatabase db, {
    required String deliveryId,
    required String orgId,
    required String userId,
    String? scannedReg,
  }) async {
    try {
      final have = await db.getConfig(_key(deliveryId));
      if (have != null && have.isNotEmpty) return;
      var reg = (scannedReg ?? '').trim();
      if (reg.isEmpty && orgId.isNotEmpty) {
        final v = await VehicleIssues.myVehicle(db, orgId, userId);
        reg = '${v?['reg_no'] ?? ''}'.trim();
      }
      if (reg.isNotEmpty) await db.setConfig(_key(deliveryId), reg);
    } catch (_) {}
  }

  static Future<String?> local(AppDatabase db, String deliveryId) async {
    try {
      final v = await db.getConfig(_key(deliveryId));
      return (v == null || v.isEmpty) ? null : v;
    } catch (_) {
      return null;
    }
  }
}

/// Vehicle number by route id for the driver's routes: this phone's copy first, then the server's
/// (read quietly; with no signal, or before SQL 552 is run, only the phone's copies show).
final routeVehiclesProvider =
    FutureProvider.autoDispose<Map<String, String>>((ref) async {
  final db = ref.watch(appDatabaseProvider);
  final user = ref.watch(authControllerProvider).valueOrNull;
  final out = <String, String>{};
  if (user == null) return out;
  try {
    final rows = await Supabase.instance.client
        .from('deliveries')
        .select('id, vehicle_reg')
        .eq('driver_id', user.id)
        .not('vehicle_reg', 'is', null)
        .order('created_at', ascending: false)
        .limit(400)
        .timeout(const Duration(seconds: 6));
    for (final r in rows) {
      final v = '${r['vehicle_reg'] ?? ''}'.trim();
      if (v.isNotEmpty) out['${r['id']}'] = v;
    }
  } catch (_) {}
  // The phone's own copy wins (it was saved at the start and never changes).
  try {
    final all = await db.select(db.appConfig).get();
    for (final c in all) {
      if (c.key.startsWith('route.veh.') && c.value.isNotEmpty) {
        out[c.key.substring('route.veh.'.length)] = c.value;
      }
    }
  } catch (_) {}
  return out;
});
