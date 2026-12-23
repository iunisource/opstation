import 'dart:convert';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/database/app_database.dart';

/// "Scan the vehicle QR to start a route" (SQL 546).
///
/// The company switch (org.fleet_scan_start) and the company's vehicle QR list are
/// saved on the phone whenever it has signal, so a scan works without signal too: the
/// vehicle is found in the saved list and the assignment is sent the next time the phone
/// is online. With signal the server decides (QR of this company, vehicle not on a job
/// with another driver) and moves the driver onto the scanned vehicle.
class VehicleScan {
  static const prefix = 'OPSVEH:';
  static String _vehKey(String org) => 'fleet.vehicles.$org';
  static String _onKey(String org) => 'fleet.scan_start.$org';
  static const _pendingKey = 'fleet.scan.pending';
  static SupabaseClient get _c => Supabase.instance.client;

  /// Saves the switch and the vehicle list; sends scans that were waiting for signal.
  /// Never throws; keeps the previous copy when anything fails.
  static DateTime? _lastRefresh;

  /// Reads the switch from the server now and saves it. Null when the phone cannot reach the
  /// server (the saved value stays).
  static Future<bool?> fetchSetting(AppDatabase db, String? orgId) async {
    if (orgId == null || orgId.isEmpty) return null;
    try {
      final cfg = await _c
          .from('app_config')
          .select('value')
          .eq('org_id', orgId)
          .eq('key', 'org.fleet_scan_start')
          .limit(1)
          .timeout(const Duration(seconds: 5));
      final on = (cfg as List).isNotEmpty && '${cfg.first['value']}' == 'true';
      await db.setConfig(_onKey(orgId), on ? 'true' : 'false');
      return on;
    } catch (_) {
      return null;
    }
  }

  /// The switch is read every time (it is small); the vehicle list at most every 10 minutes.
  /// Scans that were waiting for signal are sent. Never throws.
  static Future<void> refresh(AppDatabase db, String orgId) async {
    if (orgId.isEmpty) return;
    await _flushPending(db);
    await fetchSetting(db, orgId);
    final last = _lastRefresh;
    if (last != null && DateTime.now().difference(last) < const Duration(minutes: 10)) return;
    _lastRefresh = DateTime.now();
    try {
      final rows = await _c
          .from('fleet_vehicles')
          .select('id, reg_no, make, model, qr_token')
          .eq('org_id', orgId)
          .eq('is_active', true)
          .timeout(const Duration(seconds: 8));
      await db.setConfig(_vehKey(orgId), jsonEncode(rows));
    } catch (_) {
      _lastRefresh = null; // try again next time
    }
  }

  /// Whether this company's drivers must scan to start (last saved value).
  static Future<bool> required(AppDatabase db, String? orgId) async {
    if (orgId == null || orgId.isEmpty) return false;
    try {
      return (await db.getConfig(_onKey(orgId))) == 'true';
    } catch (_) {
      return false;
    }
  }

  static String? tokenOf(String code) {
    final t = code.trim();
    return t.startsWith(prefix) && t.length > prefix.length ? t.substring(prefix.length) : null;
  }

  static Future<Map<String, dynamic>?> _find(AppDatabase db, String orgId, String token) async {
    try {
      final raw = await db.getConfig(_vehKey(orgId));
      if (raw == null) return null;
      for (final r in jsonDecode(raw) as List) {
        final m = Map<String, dynamic>.from(r as Map);
        if ('${m['qr_token']}' == token) return m;
      }
    } catch (_) {}
    return null;
  }

  /// Checks a scanned code and assigns the vehicle to the signed-in driver. Returns the vehicle
  /// ({id, reg_no, make, model}). Throws [StateError] with a message for the driver when the
  /// route must not start (not a vehicle of this company, on a job with another driver, ...).
  static Future<Map<String, dynamic>> claim(AppDatabase db, String orgId, String code) async {
    final token = tokenOf(code);
    if (token == null) throw StateError('This QR is not a vehicle of yours.');
    final saved = await _find(db, orgId, token);
    try {
      final r = await _c.rpc('fleet_scan_assign', params: {'p_token': token}).timeout(const Duration(seconds: 8));
      final m = Map<String, dynamic>.from(r as Map);
      return {...?saved, 'id': m['vehicle_id'], 'reg_no': m['reg_no']};
    } on PostgrestException catch (e) {
      throw StateError(e.message);
    } catch (_) {
      // No signal (or too slow): fine when the vehicle is in the saved list.
      if (saved == null) {
        throw StateError('No signal, and this vehicle is not saved on the phone yet. Try again with signal.');
      }
      await _queue(db, token);
      return saved;
    }
  }

  static Future<List<String>> _pending(AppDatabase db) async {
    try {
      final raw = await db.getConfig(_pendingKey);
      if (raw == null) return [];
      return [for (final t in jsonDecode(raw) as List) '$t'];
    } catch (_) {
      return [];
    }
  }

  static Future<void> _queue(AppDatabase db, String token) async {
    final p = await _pending(db);
    p.add(token);
    await db.setConfig(_pendingKey, jsonEncode(p.length > 20 ? p.sublist(p.length - 20) : p));
  }

  static Future<void> _flushPending(AppDatabase db) async {
    final p = await _pending(db);
    if (p.isEmpty) return;
    final keep = <String>[];
    for (var i = 0; i < p.length; i++) {
      try {
        await _c.rpc('fleet_scan_assign', params: {'p_token': p[i]}).timeout(const Duration(seconds: 8));
      } on PostgrestException {
        // The server said no (e.g. the vehicle is on another driver's job): drop it.
      } catch (_) {
        keep.addAll(p.sublist(i)); // still no signal
        break;
      }
    }
    await db.setConfig(_pendingKey, jsonEncode(keep));
  }
}
