import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'device_guard.dart';

/// Sign in with a 6-digit PIN instead of email and password.
/// Works only on a phone that has already signed in once with the password (the server remembers the phone),
/// for staff logins an admin has given a PIN. The server checks the PIN and locks after wrong tries.
class PinLogin {
  static const _kReady = 'opstation_pin_ready';

  /// True when this phone has a login with a PIN, so the sign-in screen offers it.
  static Future<bool> ready() async => (await SharedPreferences.getInstance()).getBool(_kReady) ?? false;

  /// Call after every normal password sign-in: tells the server this phone may use the PIN.
  static Future<void> registerThisPhone() async {
    try {
      final d = await DeviceGuard.id();
      final n = await Supabase.instance.client.rpc('register_pin_device', params: {'p_device': d});
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kReady, (n as num) > 0);
    } catch (_) {} // older database or offline: the PIN option just does not appear
  }

  /// Checks the PIN and opens a Supabase session. Returns the account's email; throws with a message to show.
  static Future<String> exchange(String pin) async {
    final d = await DeviceGuard.id();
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
