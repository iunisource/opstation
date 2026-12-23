import 'package:audioplayers/audioplayers.dart';

import '../../../core/database/app_database.dart';
import 'driver_flags.dart';

/// Easter egg: when the company switch org.dua_safar is on, the dua for travelling is played
/// as the route starts (in place of the start chime). The switch is saved on the phone (see
/// [DriverFlags]), so it works without signal.
class DuaSafar {
  static AudioPlayer? _player;

  /// Saved value only (instant).
  static Future<bool> enabled(AppDatabase db, String? orgId) =>
      DriverFlags.saved(db, orgId, DriverFlags.duaKey);

  /// Reads the switches from the server now. Never throws.
  static Future<void> refresh(AppDatabase db, String? orgId) => DriverFlags.refresh(db, orgId);

  /// Plays the dua. Fire-and-forget; a sound problem never breaks the route start.
  static Future<void> play() async {
    try {
      final p = _player ??= AudioPlayer()..setReleaseMode(ReleaseMode.stop);
      await p.stop();
      await p.play(AssetSource('sounds/dua_safar.mp3'));
    } catch (_) {}
  }
}
