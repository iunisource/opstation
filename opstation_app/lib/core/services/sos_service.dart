import 'dart:convert';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../database/app_database.dart';

/// One person on the company's SOS list (set by the office on the web, SQL 548).
class SosContact {
  final String name;
  final String phone;
  final String email;
  final bool sms;
  final bool wa;
  final bool mail;
  const SosContact(
      {required this.name,
      required this.phone,
      required this.email,
      required this.sms,
      required this.wa,
      required this.mail});

  factory SosContact.fromJson(Map<String, dynamic> m) => SosContact(
        name: '${m['name'] ?? ''}',
        phone: '${m['phone'] ?? ''}',
        email: '${m['email'] ?? ''}',
        sms: m['sms'] != false,
        wa: m['wa'] != false,
        mail: m['mail'] != false,
      );
}

/// The result of the server's attempt: each channel is sent | partial | failed | not_configured | none.
class SosResult {
  final String sms;
  final String wa;
  final String email;
  const SosResult(this.sms, this.wa, this.email);
}

/// The driver's SOS: the alert is saved on the phone first, sent to the server (which texts,
/// WhatsApps and emails the company's SOS contacts) and, when there is no signal, kept and sent as
/// soon as the phone has signal. Nothing here throws.
class SosService {
  static const _pendingKey = 'sos.pending';
  static const _contactsKey = 'sos.contacts';
  static SupabaseClient get _c => Supabase.instance.client;

  static String newId() => 'sos_${DateTime.now().microsecondsSinceEpoch}';

  /// The saved contact list (refreshed whenever the phone has signal).
  static Future<List<SosContact>> contacts(AppDatabase db) async {
    try {
      final raw = await db.getConfig(_contactsKey);
      if (raw == null) return [];
      return [
        for (final r in jsonDecode(raw) as List)
          SosContact.fromJson(Map<String, dynamic>.from(r as Map))
      ];
    } catch (_) {
      return [];
    }
  }

  static Future<void> refreshContacts(AppDatabase db) async {
    try {
      final r = await _c
          .rpc('sos_contacts_for_me')
          .timeout(const Duration(seconds: 8));
      await db.setConfig(_contactsKey, jsonEncode(r ?? []));
    } catch (_) {}
  }

  /// Saves the alert and tries to send it now. Returns the server's answer, or null when it is
  /// waiting for signal (it is sent later by [flush]).
  static Future<SosResult?> raise(
    AppDatabase db, {
    required String id,
    String? vehicleId,
    String? vehicleReg,
    double? lat,
    double? lng,
    double? accuracy,
    bool test = false,
  }) async {
    final p = await _pending(db);
    p.add({
      'id': id,
      'vehicle_id': vehicleId,
      'vehicle_reg': vehicleReg,
      'lat': lat,
      'lng': lng,
      'acc': accuracy,
      'at': DateTime.now().toUtc().toIso8601String(),
      'test': test,
    });
    await db.setConfig(_pendingKey, jsonEncode(p));
    return (await flush(db))[id];
  }

  static Future<List<Map<String, dynamic>>> _pending(AppDatabase db) async {
    try {
      final raw = await db.getConfig(_pendingKey);
      if (raw == null) return [];
      return [
        for (final r in jsonDecode(raw) as List)
          Map<String, dynamic>.from(r as Map)
      ];
    } catch (_) {
      return [];
    }
  }

  /// Whether this alert is still waiting for signal.
  static Future<bool> isWaiting(AppDatabase db, String id) async =>
      (await _pending(db)).any((e) => e['id'] == id);

  /// Sends what is waiting; returns the server's answer for each alert that went.
  static Future<Map<String, SosResult>> flush(AppDatabase db) async {
    final out = <String, SosResult>{};
    final p = await _pending(db);
    if (p.isEmpty) return out;
    final keep = <Map<String, dynamic>>[];
    for (var i = 0; i < p.length; i++) {
      final it = p[i];
      try {
        await _c.rpc('sos_raise', params: {
          'p_id': it['id'],
          'p_vehicle_id': it['vehicle_id'],
          'p_vehicle_reg': it['vehicle_reg'],
          'p_lat': it['lat'],
          'p_lng': it['lng'],
          'p_acc': it['acc'],
          'p_at': it['at'],
          'p_test': it['test'] == true,
        }).timeout(const Duration(seconds: 10));
      } on PostgrestException {
        continue; // refused: drop it
      } catch (_) {
        keep.addAll(p.sublist(i)); // no signal
        break;
      }
      try {
        final r = await _c.functions.invoke('sos-notify',
            body: {'alert_id': it['id']}).timeout(const Duration(seconds: 40));
        final d = r.data is Map
            ? Map<String, dynamic>.from(r.data as Map)
            : <String, dynamic>{};
        out['${it['id']}'] = SosResult('${d['sms'] ?? 'none'}',
            '${d['wa'] ?? 'none'}', '${d['email'] ?? 'none'}');
      } catch (_) {
        // The alert is on the server (the office sees it on the web); the message sending is retried once.
        try {
          final r = await _c.functions.invoke('sos-notify', body: {
            'alert_id': it['id']
          }).timeout(const Duration(seconds: 40));
          final d = r.data is Map
              ? Map<String, dynamic>.from(r.data as Map)
              : <String, dynamic>{};
          out['${it['id']}'] = SosResult('${d['sms'] ?? 'none'}',
              '${d['wa'] ?? 'none'}', '${d['email'] ?? 'none'}');
        } catch (_) {
          out['${it['id']}'] = const SosResult('failed', 'failed', 'failed');
        }
      }
    }
    await db.setConfig(_pendingKey, jsonEncode(keep));
    return out;
  }

  /// "I am safe": tells the office and sends the contacts a short all-clear.
  static Future<bool> allClear(String id) async {
    try {
      await _c.rpc('sos_all_clear',
          params: {'p_id': id}).timeout(const Duration(seconds: 10));
      try {
        await _c.functions.invoke('sos-notify', body: {
          'alert_id': id,
          'kind': 'safe'
        }).timeout(const Duration(seconds: 40));
      } catch (_) {}
      return true;
    } catch (_) {
      return false;
    }
  }
}
