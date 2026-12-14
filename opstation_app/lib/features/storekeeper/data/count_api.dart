import 'package:supabase_flutter/supabase_flutter.dart';

/// Every call a Storekeeper phone makes to the server. They are all count
/// functions: nothing here reads or writes a table. (Keep it that way: a
/// Storekeeper login is locked out of the tables by SQL 506.)
class CountApi {
  static SupabaseClient get _db => Supabase.instance.client;

  /// {storekeeper, reviewer, admin, live}
  static Future<Map<String, dynamic>> myRole(String org) async {
    final r = await _db.rpc('count_my_role', params: {'p_org': org});
    return Map<String, dynamic>.from(r as Map);
  }

  /// {enabled, score (0-100 or null), counts, items, exact, close, off}: this person's accuracy over their last reviewed counts.
  static Future<Map<String, dynamic>> myAccuracy(String org) async {
    final r = await _db.rpc('count_accuracy', params: {'p_org': org});
    return Map<String, dynamic>.from(r as Map);
  }

  /// One row per item still to count: count_id, count_no, kind, status, round, product_id, name, barcode, zone, counted.
  static Future<List<Map<String, dynamic>>> myTasks(String org) async {
    final r = await _db.rpc('my_count_tasks', params: {'p_org': org});
    return (r as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
  }

  static Future<List<Map<String, dynamic>>> findProduct(String org, String q) async {
    final r = await _db.rpc('count_find_product', params: {'p_org': org, 'p_q': q});
    return (r as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
  }

  /// {saved, refused:[{client_uuid, carton_serial, message}]}. Safe to send again: each scan carries its own id.
  static Future<Map<String, dynamic>> submitScans(String count, int round, List<Map<String, dynamic>> scans) async {
    final r = await _db.rpc('submit_count_scans', params: {'p_count': count, 'p_round': round, 'p_scans': scans});
    return Map<String, dynamic>.from(r as Map);
  }

  static Future<Map<String, dynamic>> submitRecount(String count, int round) async {
    final r = await _db.rpc('submit_recount', params: {'p_count': count, 'p_round': round});
    return Map<String, dynamic>.from(r as Map);
  }

  /// Close the first count for everyone: differences then go to a recount by someone else.
  static Future<void> closeCounting(String count, {bool dropUncounted = false}) async {
    await _db.rpc('close_counting', params: {'p_count': count, 'p_drop_uncounted': dropUncounted});
  }

  /// The storekeeper is finished with this round: from now on they cannot add to it.
  static Future<void> submitRound(String count, int round) async {
    await _db.rpc('submit_count_round', params: {'p_count': count, 'p_round': round});
  }

  /// Carton labels: carton, product, product_id, qty, status, branch_id.
  static Future<List<Map<String, dynamic>>> cartonLabels(String org, List<String> nos) async {
    final r = await _db.rpc('carton_label_info', params: {'p_org': org, 'p_nos': nos});
    return (r as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
  }
}
