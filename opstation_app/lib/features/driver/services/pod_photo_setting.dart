import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/database/app_database.dart';

/// "Proof of delivery photo is optional" (company switch org.pod_photo_optional).
/// Off or never set: the photo is compulsory when a stop is marked delivered / picked up.
/// The value is saved on the phone, so it also works without signal.
class PodPhotoSetting {
  static String _key(String org) => 'pod.photo_optional.$org';

  /// True when the photo may be skipped. Saved value only (instant).
  static Future<bool> optional(AppDatabase db, String? orgId) async {
    if (orgId == null || orgId.isEmpty) return false;
    try {
      return (await db.getConfig(_key(orgId))) == 'true';
    } catch (_) {
      return false;
    }
  }

  /// Reads the switch from the server and saves it. Null when there is no signal.
  static Future<bool?> fetch(AppDatabase db, String? orgId) async {
    if (orgId == null || orgId.isEmpty) return null;
    try {
      final rows = await Supabase.instance.client
          .from('app_config')
          .select('value')
          .eq('org_id', orgId)
          .eq('key', 'org.pod_photo_optional')
          .limit(1)
          .timeout(const Duration(seconds: 5));
      final on = (rows as List).isNotEmpty && '${rows.first['value']}' == 'true';
      await db.setConfig(_key(orgId), on ? 'true' : 'false');
      return on;
    } catch (_) {
      return null;
    }
  }
}
