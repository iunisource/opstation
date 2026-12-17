import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';

/// Roles that never get a PIN: they sign in with email and password only.
const kNoPinRoles = {'admin', 'masterAdmin', 'superAdmin'};

/// Admin sets, changes or removes a staff member's app PIN (4 digits).
/// The PIN is stored hashed; it only works on phones that signed in once with the password.
Future<void> showUserPinDialog(BuildContext context, {required String userId, required String userName, required String orgId}) async {
  final c = Supabase.instance.client;
  int? phones;
  bool has = false;
  try {
    final r = await c.rpc('admin_pin_status', params: {'p_org': orgId});
    for (final e in r as List) {
      if ('${e['user_id']}' == userId) { has = true; phones = (e['phones'] as num?)?.toInt() ?? 0; }
    }
  } catch (_) {}
  if (!context.mounted) return;
  final ctl = TextEditingController();
  String? shown; // the PIN just saved, shown once so the admin can pass it on
  String? error;
  bool busy = false;
  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(builder: (ctx, setD) {
      Future<void> save() async {
        final pin = ctl.text.trim();
        if (!RegExp(r'^\d{4}$').hasMatch(pin)) { setD(() => error = 'Enter 4 digits.'); return; }
        setD(() { busy = true; error = null; });
        try {
          await c.rpc('admin_set_pin', params: {'p_user': userId, 'p_pin': pin});
          setD(() { busy = false; shown = pin; has = true; });
        } catch (e) {
          setD(() { busy = false; error = friendlyError('Could not save the PIN', e); });
        }
      }

      Future<void> remove() async {
        setD(() { busy = true; error = null; });
        try {
          await c.rpc('admin_clear_pin', params: {'p_user': userId});
          setD(() { busy = false; has = false; phones = 0; shown = null; ctl.clear(); });
        } catch (e) {
          setD(() { busy = false; error = friendlyError('Could not remove the PIN', e); });
        }
      }

      return AlertDialog(
        title: Text('App PIN for $userName'),
        content: SizedBox(
          width: 400,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(
              has ? 'A PIN is set${phones != null ? ' and enabled on $phones phone${phones == 1 ? '' : 's'}' : ''}.' : 'No PIN yet.',
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 4),
            const Text(
              'With a PIN the person can sign in to the app without typing email and password. It works only on a phone where they have '
              'already signed in once with their password, and locks after 5 wrong tries.',
              style: TextStyle(color: AppTheme.textSecondary, fontSize: 13),
            ),
            const SizedBox(height: 14),
            if (shown != null)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(color: const Color(0xFFDCFCE7), borderRadius: BorderRadius.circular(10)),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Text('PIN saved. Tell it to them now: it cannot be shown again.', style: TextStyle(fontWeight: FontWeight.w600, color: Color(0xFF166534))),
                  const SizedBox(height: 6),
                  SelectableText(shown!, style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w800, letterSpacing: 6)),
                ]),
              )
            else
              Row(children: [
                Expanded(
                  child: TextField(
                    controller: ctl,
                    keyboardType: TextInputType.number,
                    maxLength: 4,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: InputDecoration(labelText: has ? 'New PIN (4 digits)' : 'PIN (4 digits)', counterText: '', isDense: true, border: const OutlineInputBorder()),
                    onSubmitted: (_) => busy ? null : save(),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: busy ? null : () {
                    final r = Random.secure();
                    String p;
                    do { p = List.generate(4, (_) => r.nextInt(10)).join(); } while (RegExp(r'^(\d)\1{3}$').hasMatch(p) || '0123456789012'.contains(p) || '9876543210987'.contains(p));
                    setD(() => ctl.text = p);
                  },
                  child: const Text('Generate'),
                ),
              ]),
            if (error != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(error!, style: const TextStyle(color: Color(0xFFB91C1C)))),
          ]),
        ),
        actions: [
          if (has && shown == null) TextButton(onPressed: busy ? null : remove, child: const Text('Remove PIN', style: TextStyle(color: Color(0xFFB91C1C)))),
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(shown != null ? 'Done' : 'Cancel')),
          if (shown == null) ElevatedButton(onPressed: busy ? null : save, child: Text(has ? 'Change PIN' : 'Set PIN')),
        ],
      );
    }),
  );
  ctl.dispose();
}
