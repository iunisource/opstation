import 'dart:async';
import 'package:audioplayers/audioplayers.dart';

/// Plays the distinct "new job" alarm for drivers.
///
/// Uses a single reusable AudioPlayer. The sound is a synthesized two-tone
/// alarm bundled at assets/sounds/new_job_alarm.wav — deliberately different
/// from a normal notification chime so a driver notices a new assignment.
class AlarmSound {
  AlarmSound._();
  static final AlarmSound instance = AlarmSound._();

  final AudioPlayer _player = AudioPlayer();
  bool _ready = false;

  Future<void> _ensure() async {
    if (_ready) return;
    // Low latency = fire-and-forget alert, not media playback.
    await _player.setPlayerMode(PlayerMode.lowLatency);
    await _player.setReleaseMode(ReleaseMode.stop);
    _ready = true;
  }

  // A second player for the long, loud alert (stock counts): looped for several
  // seconds at full volume on the phone's ALARM volume, so it is heard even when
  // the media volume is low.
  final AudioPlayer _longPlayer = AudioPlayer();
  Timer? _longTimer;

  /// Ring the same alarm on repeat for [seconds] (default 5) at full volume.
  /// Never throws.
  Future<void> playLong({int seconds = 5}) async {
    try {
      _longTimer?.cancel();
      await _longPlayer.stop();
      await _longPlayer.setAudioContext(AudioContext(
        android: const AudioContextAndroid(
          usageType: AndroidUsageType.alarm,
          contentType: AndroidContentType.sonification,
          audioFocus: AndroidAudioFocus.gain,
        ),
      ));
      await _longPlayer.setReleaseMode(ReleaseMode.loop);
      await _longPlayer.setVolume(1.0);
      await _longPlayer.play(AssetSource('sounds/new_job_alarm.wav'));
      _longTimer = Timer(Duration(seconds: seconds), () {
        _longPlayer.stop();
      });
    } catch (_) {
      // Swallow: a busy or missing player must not break message handling.
    }
  }

  /// Play the alarm once. Safe to call from a notification handler —
  /// never throws (audio failures must not break message handling).
  Future<void> play() async {
    try {
      await _ensure();
      await _player.stop(); // restart if already playing
      await _player.play(AssetSource('sounds/new_job_alarm.wav'));
    } catch (_) {
      // Swallow — a missing/again-busy player must not crash the FCM handler.
    }
  }
}
