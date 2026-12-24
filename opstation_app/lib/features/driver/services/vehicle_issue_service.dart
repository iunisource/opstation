import 'dart:convert';
import 'dart:io';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/database/app_database.dart';

/// A driver reporting what is wrong with his vehicle (SQL 548: fleet_issues).
///
/// The report is saved on the phone first and sent right away; when there is no signal it waits
/// and goes the next time the phone syncs. A photo (optional) is uploaded to the fleet-photos
/// bucket under `<org>/issues/<id>.jpg`.
class VehicleIssues {
  static const _pendingKey = 'fleet.issue.pending';
  static SupabaseClient get _c => Supabase.instance.client;

  static const categories = [
    'brakes',
    'tyre',
    'engine',
    'fluids',
    'battery',
    'lights',
    'accident',
    'body',
    'other'
  ];
  static const severities = ['can_drive', 'repair_soon', 'cannot_drive'];

  /// The company's vehicles saved on the phone (see VehicleScan.refresh).
  static Future<List<Map<String, dynamic>>> savedVehicles(
      AppDatabase db, String orgId) async {
    try {
      final raw = await db.getConfig('fleet.vehicles.$orgId');
      if (raw == null) return [];
      return [
        for (final r in jsonDecode(raw) as List)
          Map<String, dynamic>.from(r as Map)
      ];
    } catch (_) {
      return [];
    }
  }

  /// The vehicle this driver is on (his id is in the vehicle's driver list), else null.
  static Future<Map<String, dynamic>?> myVehicle(
      AppDatabase db, String orgId, String userId) async {
    for (final v in await savedVehicles(db, orgId)) {
      final ids = v['driver_ids'];
      if (ids is List && ids.map((e) => '$e').contains(userId)) return v;
    }
    return null;
  }

  static String newId() => 'iss_${DateTime.now().microsecondsSinceEpoch}';

  /// Saves the report and tries to send it. Returns true when it reached the office, false when it
  /// is waiting for signal.
  static Future<bool> report(
    AppDatabase db, {
    required String orgId,
    String? vehicleId,
    String? vehicleReg,
    required String category,
    required String severity,
    String? note,
    String? photoPath,
    double? lat,
    double? lng,
  }) async {
    final item = <String, dynamic>{
      'id': newId(),
      'org': orgId,
      'vehicle_id': vehicleId,
      'vehicle_reg': vehicleReg,
      'category': category,
      'severity': severity,
      'note': note,
      'photo_path': photoPath,
      'lat': lat,
      'lng': lng,
    };
    final p = await _pending(db);
    p.add(item);
    await db.setConfig(_pendingKey, jsonEncode(p));
    await flush(db);
    return !(await _pending(db)).any((e) => e['id'] == item['id']);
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

  /// Sends the reports that are waiting. Never throws.
  static Future<void> flush(AppDatabase db) async {
    final p = await _pending(db);
    if (p.isEmpty) return;
    final keep = <Map<String, dynamic>>[];
    for (var i = 0; i < p.length; i++) {
      final it = p[i];
      try {
        String? url = it['photo_url'] as String?;
        final path = it['photo_path'] as String?;
        if (url == null &&
            path != null &&
            path.isNotEmpty &&
            File(path).existsSync()) {
          final storagePath = '${it['org']}/issues/${it['id']}.jpg';
          await _c.storage
              .from('fleet-photos')
              .uploadBinary(storagePath, await File(path).readAsBytes(),
                  fileOptions: const FileOptions(
                      contentType: 'image/jpeg', upsert: true))
              .timeout(const Duration(seconds: 25));
          url = _c.storage.from('fleet-photos').getPublicUrl(storagePath);
          it['photo_url'] = url;
        }
        await _c.rpc('fleet_issue_report', params: {
          'p_id': it['id'],
          'p_vehicle_id': it['vehicle_id'],
          'p_vehicle_reg': it['vehicle_reg'],
          'p_category': it['category'],
          'p_severity': it['severity'],
          'p_note': it['note'],
          'p_photo_url': url,
          'p_lat': it['lat'],
          'p_lng': it['lng'],
        }).timeout(const Duration(seconds: 12));
      } on PostgrestException {
        // The server refused this one (e.g. the user was removed): drop it, do not retry for ever.
      } catch (_) {
        keep.addAll(p.sublist(i)); // no signal yet
        break;
      }
    }
    await db.setConfig(_pendingKey, jsonEncode(keep));
  }
}
