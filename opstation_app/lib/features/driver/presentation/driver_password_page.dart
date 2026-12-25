import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../auth/providers/auth_controller.dart';
import '../../team/providers/team_controller.dart';
import '../ui/driver_colors.dart';
import '../ui/driver_i18n.dart';

/// The driver's own password page: the same call and the same 6-letter rule as the shared page, in
/// the driver's colours and language. A green tick shows on each field that is right, and Save turns
/// green when all three are.
class DriverPasswordPage extends ConsumerStatefulWidget {
  const DriverPasswordPage({super.key});

  @override
  ConsumerState<DriverPasswordPage> createState() => _DriverPasswordPageState();
}

class _DriverPasswordPageState extends ConsumerState<DriverPasswordPage> {
  final _old = TextEditingController();
  final _new = TextEditingController();
  final _again = TextEditingController();
  bool _show = false;
  bool _saving = false;

  @override
  void dispose() {
    _old.dispose();
    _new.dispose();
    _again.dispose();
    super.dispose();
  }

  bool get _oldOk => _old.text.isNotEmpty;
  bool get _newOk => _new.text.length >= 6;
  bool get _againOk => _again.text.isNotEmpty && _again.text == _new.text;
  bool get _ready => _oldOk && _newOk && _againOk && !_saving;

  Future<void> _save() async {
    final actor = ref.read(authControllerProvider).valueOrNull;
    if (actor == null || !_ready) return;
    setState(() => _saving = true);
    final ok = await ref.read(teamControllerProvider.notifier).changeOwnPassword(
          id: actor.id,
          currentPassword: _old.text,
          newPassword: _new.text,
        );
    if (!mounted) return;
    setState(() => _saving = false);
    if (ok) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('${urWord('passchanged')} / ${enWord('passchanged')}')));
      Navigator.of(context).pop();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          backgroundColor: DC.red,
          content: Text(dt(ref, 'پرانا پاس ورڈ غلط ہے',
              'Current password is incorrect.'))));
    }
  }

  Widget _field(TextEditingController c, String k, bool ok) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Bi.w(k, color: DC.ink, urSize: 18, enSize: 11),
          const SizedBox(height: 4),
          TextField(
            controller: c,
            obscureText: !_show,
            onChanged: (_) => setState(() {}),
            textDirection: TextDirection.ltr,
            style: TextStyle(color: DC.ink, fontSize: 20),
            decoration: InputDecoration(
              filled: true,
              fillColor: DC.card,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
              border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: BorderSide.none),
              suffixIcon: ok
                  ? const Icon(Icons.check_circle, size: 28, color: DC.green)
                  : null,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    ref.watch(driverLangProvider);
    return DriverScope(
      child: DriverDir(
        child: Scaffold(
          backgroundColor: DC.bg,
          appBar: AppBar(
            backgroundColor: DC.card,
            foregroundColor: DC.ink,
            surfaceTintColor: DC.card,
            toolbarHeight: 58,
            leading: const BackButton(),
            title: Bi.w('setpass', color: DC.ink, urSize: 20, enSize: 12),
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
            children: [
              _field(_old, 'oldpass', _oldOk),
              _field(_new, 'newpass', _newOk),
              Padding(
                padding: const EdgeInsets.only(bottom: 10, top: 0),
                child: Bi.w('atleast6',
                    color: DC.mute, urSize: 15, enSize: 10, bold: false),
              ),
              _field(_again, 'newpass2', _againOk),
              SizedBox(
                height: 48,
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    onPressed: () => setState(() => _show = !_show),
                    icon: Icon(_show ? Icons.visibility_off : Icons.visibility,
                        size: 24, color: DC.ink),
                    label: Text(_show ? '••••' : 'abc',
                        style: TextStyle(color: DC.ink, fontSize: 16)),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                height: 56,
                child: ElevatedButton(
                  onPressed: _ready ? _save : null,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: DC.green,
                    foregroundColor: Colors.white,
                    disabledBackgroundColor: DC.grey,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(18)),
                  ),
                  child: _saving
                      ? const SizedBox(
                          width: 26,
                          height: 26,
                          child: CircularProgressIndicator(
                              strokeWidth: 3, color: Colors.white))
                      : Bi.w('save',
                          color: _ready ? Colors.white : DC.mute,
                          urSize: 24,
                          enSize: 14,
                          align: TextAlign.center),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
