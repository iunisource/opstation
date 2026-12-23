import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_tts/flutter_tts.dart';

/// Spoken confirmations for the retailer ("Your order has been placed/approved").
///
/// TTS only runs while the app is foregrounded — Android won't let a killed app
/// speak — so callers fire this on placement (always foreground) and on approval
/// when the app is open or has just been opened from the notification.
class TtsService {
  final FlutterTts _tts = FlutterTts();
  bool _init = false;
  DateTime? _lastAt;
  String? _lastMsg;

  Future<void> _ensureInit() async {
    if (_init) return;
    _init = true;
    try {
      await _tts.awaitSpeakCompletion(true);
      await _tts.setSpeechRate(0.5);
      await _tts.setVolume(1.0);
      await _tts.setPitch(1.0);
    } catch (_) {}
  }

  /// Speaks [text]. [lang] is a BCP-47 tag (e.g. en-US, ur-PK); if the device
  /// lacks that voice it's ignored and the default voice is used. Identical
  /// messages within a few seconds are dropped so a push + realtime pair that
  /// both fire don't speak twice.
  ///
  /// [force] always plays (a button the user tapped): it skips that "same text within 6 seconds"
  /// rule. [strict] never falls back to another voice: when the phone has no voice for [lang] it
  /// speaks nothing and returns false (an Urdu text is not read with an English voice).
  /// Returns true when it spoke (or the message was dropped as a repeat), false when strict found
  /// no voice. With awaitSpeakCompletion on, the future completes when the speech has ended.
  Future<bool> speak(String text,
      {String lang = 'en-US', bool force = false, bool strict = false}) async {
    final now = DateTime.now();
    if (!force &&
        _lastMsg == text &&
        _lastAt != null &&
        now.difference(_lastAt!) < const Duration(seconds: 6)) {
      return true;
    }
    _lastMsg = text;
    _lastAt = now;
    try {
      await _ensureInit();
      try {
        final r = await _tts.setLanguage(lang);
        if (strict && !(r == 1 || r == true)) return false;
      } catch (_) {
        // Fall back to the engine default voice (not when strict).
        if (strict) return false;
      }
      await _tts.stop();
      await _tts.speak(text);
      return true;
    } catch (_) {
      return !strict;
    }
  }

  /// Stops speaking at once.
  Future<void> stop() async {
    try {
      await _tts.stop();
    } catch (_) {}
  }

  /// Whether the phone has a voice for [lang] (e.g. ur-PK).
  Future<bool> hasVoice(String lang) async {
    try {
      await _ensureInit();
      final r = await _tts.isLanguageAvailable(lang);
      return r == true || r == 1;
    } catch (_) {
      return false;
    }
  }
}

final ttsProvider = Provider<TtsService>((_) => TtsService());
