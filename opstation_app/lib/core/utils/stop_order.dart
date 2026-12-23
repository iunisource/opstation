import 'dart:convert';

import 'package:drift/drift.dart';

import '../database/app_database.dart';

/// The order a driver gave to the pending stops of a job, waiting to reach the server.
///
/// Kept on the phone (app_config, one record per delivery: stop id -> sequence) until the
/// server has taken it. While a record exists:
///  - the periodic sync sends only the `sequence` column of those stops (an update by id), never
///    the whole row, so nothing the office changed meanwhile is overwritten and no customer SMS
///    fires again;
///  - a pull (_pullDeliveryStops) keeps the phone's sequence instead of putting the old one back.
/// When nothing is waiting, the server's sequence wins, as before.
class StopOrder {
  static const _prefix = 'delivery.order.';
  static String key(String deliveryId) => '$_prefix$deliveryId';

  /// Every waiting record: delivery id -> {stop id -> sequence}.
  static Future<Map<String, Map<String, int>>> readAll(AppDatabase db) async {
    final out = <String, Map<String, int>>{};
    try {
      final rows = await (db.select(db.appConfig)..where((c) => c.key.like('$_prefix%'))).get();
      for (final r in rows) {
        final m = _decode(r.value);
        if (m.isNotEmpty) out[r.key.substring(_prefix.length)] = m;
      }
    } catch (_) {}
    return out;
  }

  /// Stop id -> sequence over all waiting records (what a pull must respect).
  static Future<Map<String, int>> waitingSequences(AppDatabase db) async {
    final all = await readAll(db);
    return {for (final m in all.values) ...m};
  }

  static Map<String, int> _decode(String raw) {
    if (raw.trim().isEmpty) return const {};
    try {
      final v = jsonDecode(raw);
      if (v is! Map) return const {};
      return {
        for (final e in v.entries)
          if (e.value is num) '${e.key}': (e.value as num).toInt(),
      };
    } catch (_) {
      return const {};
    }
  }

  /// Adds (or replaces) the waiting sequences of a delivery.
  static Future<void> put(AppDatabase db, String deliveryId, Map<String, int> seqs) async {
    final cur = _decode(await db.getConfig(key(deliveryId)) ?? '');
    final merged = {...cur, ...seqs};
    await db.setConfig(key(deliveryId), jsonEncode(merged));
  }

  static Future<void> replace(AppDatabase db, String deliveryId, Map<String, int> seqs) async {
    if (seqs.isEmpty) {
      await db.deleteConfig(key(deliveryId));
    } else {
      await db.setConfig(key(deliveryId), jsonEncode(seqs));
    }
  }

  /// Sends what is waiting. [push] sends one stop's sequence and returns true when the server
  /// changed that row, false when it refused (no row came back), and throws when it could not be
  /// reached. A record is dropped once everything in it has been taken, or when its job is no
  /// longer assigned / in progress (a finished job keeps the order it had; nothing more to send).
  static Future<void> pushWaiting(AppDatabase db, Future<bool> Function(String stopId, int sequence) push) async {
    final all = await readAll(db);
    for (final e in all.entries) {
      final deliveryId = e.key;
      final d = await (db.select(db.deliveries)..where((t) => t.id.equals(deliveryId))).getSingleOrNull();
      if (d == null || (d.status != 'assigned' && d.status != 'in_progress')) {
        await db.deleteConfig(key(deliveryId));
        continue;
      }
      final left = Map<String, int>.of(e.value);
      try {
        for (final s in e.value.entries) {
          final ok = await push(s.key, s.value);
          if (ok) left.remove(s.key);
        }
      } catch (_) {
        // offline or timed out: keep what is left, try again at the next sync
      }
      if (left.length != e.value.length) await replace(db, deliveryId, left);
    }
  }
}
