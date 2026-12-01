import 'dart:convert';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../database/app_database.dart';

/// Go Paperless (Admin Settings -> "Go Paperless — Cash Receipts").
///
/// ON: the app issues the CR# itself — "CR-AH-0043": the person's letters and a
/// running number that never repeats. The numbers are handed out by the server
/// in small batches and kept on the phone, so a receipt can be issued with no
/// signal. OFF (or no number left): the CR# is typed from the paper slip, as before.
class PaperlessReceipts {
  PaperlessReceipts._();

  static const _key = 'cache.paperless_receipts';
  static bool on = false;
  static String? prefix;
  static List<int> pool = [];
  static bool _loaded = false;

  /// "CR-AH-0043" or "CR-AH-0043 | B1250" (auto number, then the paper slip ref).
  static final _auto = RegExp(r'^CR-[A-Z][A-Z0-9]*-\d{4,6}(\s*\|.*)?$');
  static bool isAuto(String? receipt) => receipt != null && _auto.hasMatch(receipt.trim());

  static Future<void> ensureLoaded(AppDatabase db) async {
    if (_loaded) return;
    _loaded = true;
    try {
      final raw = await db.getConfig(_key);
      if (raw == null || raw.isEmpty) return;
      final m = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      on = m['on'] == true;
      prefix = m['prefix'] as String?;
      pool = [for (final n in (m['pool'] as List? ?? const [])) if (n is num) n.toInt()];
    } catch (_) {}
  }

  static Future<void> _save(AppDatabase db) async {
    try {
      await db.setConfig(_key, jsonEncode({'on': on, 'prefix': prefix, 'pool': pool}));
    } catch (_) {}
  }

  /// Asks the server whether Go Paperless is on and tops the pool up to ~30
  /// numbers when it runs low. Offline: keeps what the phone has.
  static Future<void> refresh(AppDatabase db, String orgId, String userId) async {
    try {
      await ensureLoaded(db);
      final want = pool.length < 10 ? 30 - pool.length : 0;
      final r = await Supabase.instance.client
          .rpc('paperless_pool', params: {'p_org': orgId, 'p_user': userId, 'p_want': want});
      final m = Map<String, dynamic>.from(r as Map);
      on = m['on'] == true;
      if (on) {
        prefix = m['prefix'] as String? ?? prefix;
        final add = [for (final n in (m['numbers'] as List? ?? const [])) if (n is num) n.toInt()];
        if (add.isNotEmpty) pool = [...pool, ...add];
      }
      await _save(db);
    } catch (_) {
      // Offline / not set up on the server yet — keep the copy on the phone.
    }
  }

  static String format(int n) => 'CR-$prefix-${n.toString().padLeft(4, '0')}';

  /// The next number to show — not used up until [consume].
  static String? peek() => (on && prefix != null && pool.isNotEmpty) ? format(pool.first) : null;

  /// Call once the receipt is saved on a visit.
  static Future<void> consume(AppDatabase db, String receipt) async {
    final head = receipt.split('|').first.trim();
    final parts = head.split('-');
    if (parts.length != 3) return;
    final n = int.tryParse(parts[2]);
    if (n == null) return;
    pool = [for (final x in pool) if (x != n) x];
    await _save(db);
  }
}
