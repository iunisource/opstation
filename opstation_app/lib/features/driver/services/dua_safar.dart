import 'package:audioplayers/audioplayers.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/database/app_database.dart';

/// Easter egg: when the company switch org.dua_safar is on, the dua for travelling is played
/// as the route starts (in place of the start chime). The switch is saved on the phone, so it
/// works without signal; it is read again from the server whenever the driver home loads.
class DuaSafar {
  static String _key(String org) => 'dua.safar.$org';
  static AudioPlayer? _player;

  /// Saved value only (instant).
  static Future<bool> enabled(AppDatabase db, String? orgId) async {
    if (orgId == null || orgId.isEmpty) return false;
    try {
      return (await db.getConfig(_key(orgId))) == 'true';
    } catch (_) {
      return false;
    }
  }

  /// Reads the switch from the server and saves it. Never throws.
  static Future<void> refresh(AppDatabase db, String? orgId) async {
    if (orgId == null || orgId.isEmpty) return;
    try {
      final rows = await Supabase.instance.client
          .from('app_config')
          .select('value')
          .eq('org_id', orgId)
          .eq('key', 'org.dua_safar')
          .limit(1)
          .timeout(const Duration(seconds: 5));
      final on = (rows as List).isNotEmpty && '${rows.first['value']}' == 'true';
      await db.setConfig(_key(orgId), on ? 'true' : 'false');
    } catch (_) {}
  }

  /// Plays the dua. Fire-and-forget; a sound problem never breaks the route start.
  static Future<void> play() async {
    try {
      final p = _player ??= AudioPlayer()..setReleaseMode(ReleaseMode.stop);
      await p.stop();
      await p.play(AssetSource('sounds/dua_safar.mp3'));
    } catch (_) {}
  }
}
