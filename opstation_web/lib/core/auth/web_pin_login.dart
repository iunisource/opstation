import 'dart:html' as html;
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Sign in with a 4-digit PIN instead of email and password (same server side as the phone app: SQL 515/517
/// and the `pin-login` function). Works only in a browser that has already signed in once with the password:
/// the server remembers this browser by a random id kept in its storage. Admins never have a PIN.
class WebPinLogin {
  static const _kDevice = 'opstation_web_device';
  static const _kReady = 'opstation_pin_ready';

  /// A random id for this browser, created the first time.
  static String deviceId() {
    try {
      final s = html.window.localStorage;
      var id = s[_kDevice];
      if (id == null || id.length < 16) {
        final r = Random.secure();
        id = 'web-${List.generate(16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
        s[_kDevice] = id;
      }
      return id;
    } catch (_) {
      return '';
    }
  }

  /// True when this browser has a login with a PIN, so the sign-in page offers it.
  static Future<bool> ready() async => (await SharedPreferences.getInstance()).getBool(_kReady) ?? false;

  /// Call after every successful sign-in: tells the server this browser may use the PIN.
  static Future<void> registerThisBrowser() async {
    try {
      final d = deviceId();
      if (d.isEmpty) return;
      final n = await Supabase.instance.client.rpc('register_pin_device', params: {'p_device': d});
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kReady, (n as num) > 0);
    } catch (_) {} // older database or offline: the PIN option just does not appear
  }

  /// Checks the PIN and opens a Supabase session. Returns the account's email; throws with a message to show.
  static Future<String> exchange(String pin) async {
    final d = deviceId();
    if (d.isEmpty) throw Exception('This browser cannot keep a PIN. Use email and password.');
    final FunctionResponse res;
    try {
      res = await Supabase.instance.client.functions
          .invoke('pin-login', body: {'device': d, 'pin': pin})
          .timeout(const Duration(seconds: 25));
    } on FunctionException catch (e) {
      throw Exception(e.status == 404
          ? 'PIN sign-in is not switched on yet. Use email and password.'
          : 'Could not check the PIN. Try again, or use email and password.');
    }
    final data = res.data;
    if (data is! Map || data['ok'] != true) {
      throw Exception(data is Map ? '${data['message'] ?? 'Wrong PIN.'}' : 'Could not sign in. Try again.');
    }
    await Supabase.instance.client.auth.verifyOTP(type: OtpType.magiclink, tokenHash: '${data['token_hash']}');
    return '${data['email']}';
  }
}
