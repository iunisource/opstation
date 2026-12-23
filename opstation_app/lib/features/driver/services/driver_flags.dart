import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/database/app_database.dart';

/// The company switches the driver app needs, read through the server function
/// driver_flags() (SQL 547) and saved on the phone, so they also work without signal.
/// If the function is not installed yet, the settings table is read directly instead.
class DriverFlags {
  static const scanKey = 'org.fleet_scan_start';
  static const podKey = 'org.pod_photo_optional';
  static const duaKey = 'org.dua_safar';
  static const _keys = [scanKey, podKey, duaKey];

  static DateTime? _last;
  static Future<bool>? _running;

  /// Reads the switches and saves them. Calls made within 15 seconds of the last good one
  /// do nothing. Returns true when the phone has fresh values. Never throws.
  static Future<bool> refresh(AppDatabase db, String? orgId, {bool force = false}) {
    if (orgId == null || orgId.isEmpty) return Future.value(false);
    final last = _last;
    if (!force && last != null && DateTime.now().difference(last) < const Duration(seconds: 15)) {
      return Future.value(true);
    }
    return _running ??= _run(db, orgId).whenComplete(() => _running = null);
  }

  static Future<bool> _run(AppDatabase db, String orgId) async {
    Map<String, String>? got;
    try {
      final r = await Supabase.instance.client.rpc('driver_flags').timeout(const Duration(seconds: 6));
      if (r is Map) got = {for (final e in r.entries) '${e.key}': '${e.value}'};
    } catch (_) {}
    if (got == null) {
      try {
        final rows = await Supabase.instance.client
            .from('app_config')
            .select('key, value, branch_id')
            .eq('org_id', orgId)
            .inFilter('key', _keys)
            .timeout(const Duration(seconds: 6));
        got = {};
        for (final r in rows as List) {
          final k = '${r['key']}';
          if (r['branch_id'] == null || !got.containsKey(k)) got[k] = '${r['value']}';
        }
      } catch (_) {
        return false;
      }
    }
    for (final k in _keys) {
      await db.setConfig(_cacheKey(k, orgId), got[k] == 'true' ? 'true' : 'false');
    }
    _last = DateTime.now();
    return true;
  }

  static String _cacheKey(String key, String org) => switch (key) {
        scanKey => 'fleet.scan_start.$org',
        podKey => 'pod.photo_optional.$org',
        _ => 'dua.safar.$org',
      };

  /// The saved value of a switch (false when never read).
  static Future<bool> saved(AppDatabase db, String? orgId, String key) async {
    if (orgId == null || orgId.isEmpty) return false;
    try {
      return (await db.getConfig(_cacheKey(key, orgId))) == 'true';
    } catch (_) {
      return false;
    }
  }
}
