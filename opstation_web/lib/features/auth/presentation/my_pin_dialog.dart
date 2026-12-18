import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/auth/web_pin_login.dart';
import '../../../core/theme/app_theme.dart';
import '../auth_controller.dart';

/// Admin, master admin and super admin logins never have a PIN.
bool canHavePin(WebUser? u) =>
    u != null && u.role != WebUserRole.admin && u.role != WebUserRole.masterAdmin && u.role != WebUserRole.superAdmin;

/// A staff member sets, changes or removes their OWN 4-digit PIN (user menu → "My PIN").
/// The current password is asked first, so a screen left open cannot be used to set a PIN.
Future<void> showMyPinDialog(BuildContext context, WebUser user) {
  return showDialog(context: context, builder: (_) => _MyPinDialog(user: user));
}

class _MyPinDialog extends StatefulWidget {
  const _MyPinDialog({required this.user});
  final WebUser user;
  @override
  State<_MyPinDialog> createState() => _MyPinDialogState();
}

class _MyPinDialogState extends State<_MyPinDialog> {
  final _pass = TextEditingController();
  final _pin = TextEditingController();
  final _pin2 = TextEditingController();
  bool _has = false, _loaded = false, _busy = false, _done = false, _removed = false;
  int _phones = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _pass.dispose();
    _pin.dispose();
    _pin2.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final r = await Supabase.instance.client.rpc('my_pin_status');
      final m = (r as List).isNotEmpty ? Map<String, dynamic>.from(r.first as Map) : <String, dynamic>{};
      if (!mounted) return;
      setState(() {
        _has = m['has_pin'] == true;
        _phones = (m['phones'] as num?)?.toInt() ?? 0;
        _loaded = true;
      });
    } catch (_) {
      if (mounted) setState(() => _loaded = true);
    }
  }

  /// True when the typed password is right for this login.
  Future<bool> _passwordOk() async {
    if (_pass.text.isEmpty) {
      setState(() => _error = 'Enter your current password.');
      return false;
    }
    try {
      await Supabase.instance.client.auth.signInWithPassword(email: widget.user.email, password: _pass.text);
      return true;
    } on AuthException {
      setState(() => _error = 'Current password is incorrect.');
      return false;
    }
  }

  Future<void> _save() async {
    final pin = _pin.text.trim();
    if (!RegExp(r'^\d{4}$').hasMatch(pin)) { setState(() => _error = 'The PIN must be 4 digits.'); return; }
    if (pin != _pin2.text.trim()) { setState(() => _error = 'The two PINs are not the same.'); return; }
    setState(() { _busy = true; _error = null; });
    try {
      if (!await _passwordOk()) { setState(() => _busy = false); return; }
      await Supabase.instance.client.rpc('set_my_pin', params: {'p_pin': pin});
      await WebPinLogin.registerThisBrowser(); // this browser can use it from now on
      if (mounted) setState(() { _busy = false; _done = true; });
    } catch (e) {
      final t = '$e';
      final m = RegExp(r'message: ([^,}]+)').firstMatch(t)?.group(1);
      if (mounted) setState(() { _busy = false; _error = m ?? 'Could not save the PIN. Try again.'; });
    }
  }

  Future<void> _remove() async {
    setState(() { _busy = true; _error = null; });
    try {
      if (!await _passwordOk()) { setState(() => _busy = false); return; }
      await Supabase.instance.client.rpc('clear_my_pin');
      await WebPinLogin.registerThisBrowser(); // clears the "PIN ready" flag on this browser
      if (mounted) setState(() { _busy = false; _done = true; _removed = true; });
    } catch (_) {
      if (mounted) setState(() { _busy = false; _error = 'Could not remove the PIN. Try again.'; });
    }
  }

  InputDecoration _dec(String label) =>
      InputDecoration(labelText: label, isDense: true, counterText: '', border: const OutlineInputBorder());

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('My PIN'),
      content: SizedBox(
        width: 380,
        child: !_loaded
            ? const SizedBox(height: 60, child: Center(child: CircularProgressIndicator(strokeWidth: 2)))
            : _done
                ? Text(_removed
                    ? 'Your PIN has been removed. You will sign in with email and password.'
                    : 'Your PIN is saved. Next time, this browser will ask for the PIN instead of email and password.')
                : Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(
                      _has ? 'You have a PIN${_phones > 0 ? ' (used on $_phones device${_phones == 1 ? '' : 's'})' : ''}.' : 'You have no PIN yet.',
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      'A 4-digit PIN lets you sign in without typing email and password, on a browser or phone where you have already '
                      'signed in once with your password. It locks after 5 wrong tries.',
                      style: TextStyle(color: AppTheme.textSecondary, fontSize: 13),
                    ),
                    const SizedBox(height: 14),
                    TextField(controller: _pass, obscureText: true, enabled: !_busy, decoration: _dec('Current password')),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _pin,
                      obscureText: true,
                      enabled: !_busy,
                      keyboardType: TextInputType.number,
                      maxLength: 4,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: _dec(_has ? 'New PIN (4 digits)' : 'PIN (4 digits)'),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _pin2,
                      obscureText: true,
                      enabled: !_busy,
                      keyboardType: TextInputType.number,
                      maxLength: 4,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: _dec('Type the PIN again'),
                      onSubmitted: (_) => _busy ? null : _save(),
                    ),
                    if (_error != null)
                      Padding(padding: const EdgeInsets.only(top: 8), child: Text(_error!, style: const TextStyle(color: Color(0xFFB91C1C)))),
                  ]),
      ),
      actions: [
        if (_loaded && !_done && _has)
          TextButton(onPressed: _busy ? null : _remove, child: const Text('Remove my PIN', style: TextStyle(color: Color(0xFFB91C1C)))),
        TextButton(onPressed: () => Navigator.pop(context), child: Text(_done ? 'Done' : 'Cancel')),
        if (_loaded && !_done)
          ElevatedButton(
            onPressed: _busy ? null : _save,
            child: _busy
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                : Text(_has ? 'Change PIN' : 'Set PIN'),
          ),
      ],
    );
  }
}
