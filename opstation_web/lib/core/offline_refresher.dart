// ignore_for_file: avoid_web_libraries_in_flutter
import 'dart:async';
import 'dart:html' as html;

import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import 'offline_cache.dart';
import 'relay_http_client.dart';

/// Keeps the saved copies fresh without anyone asking: while the app is open, online and in front, it
/// quietly asks again for saved answers older than a few hours, one at a time, a few per round. What it
/// fetches is exactly what screens asked for before, so those screens open with recent data next time.
class OfflineRefresher {
  static Timer? _timer;
  static bool _busy = false;
  static const _age = Duration(hours: 3);
  static const _perRound = 40;

  static void start(String anonKey) {
    _timer?.cancel();
    Timer(const Duration(seconds: 45), () => _round(anonKey));
    _timer = Timer.periodic(const Duration(minutes: 20), (_) => _round(anonKey));
  }

  static Future<void> _round(String anonKey) async {
    if (_busy) return;
    final client = RelayHttpClient.instance;
    final session = Supabase.instance.client.auth.currentSession;
    if (client == null || session == null) return;
    if (html.window.navigator.onLine == false || html.document.hidden == true) return;
    _busy = true;
    try {
      final rows = await OfflineCache.stale(_age, _perRound);
      for (final r in rows) {
        if (html.window.navigator.onLine == false) break;
        if (Supabase.instance.client.auth.currentSession == null) break;
        final u = '${r['u']}';
        if (!u.startsWith('/rest/v1/')) continue;
        final method = '${r['m']}';
        final req = http.Request(method, Uri.parse('${Uri.base.origin}/sb$u'))
          ..headers['apikey'] = anonKey
          ..headers['Authorization'] = 'Bearer ${Supabase.instance.client.auth.currentSession!.accessToken}'
          ..headers['Accept'] = 'application/json';
        if (method == 'POST') {
          req.headers['Content-Type'] = 'application/json';
          req.body = '${r['b'] ?? '{}'}';
        }
        try {
          final resp = await client.send(req);
          await resp.stream.drain<void>();
        } catch (_) {
          break; // network trouble: try again next round
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    } finally {
      _busy = false;
    }
  }
}
