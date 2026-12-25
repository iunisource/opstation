import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ui/driver_colors.dart';
import '../ui/driver_i18n.dart';

/// The phone remembers when the last staff sign-in was a driver; only then the shared sign-in screen
/// shows this look. Everyone else sees the usual screen. The sign-in itself is not changed: this
/// widget only draws the screen and calls what the shared screen gives it.
const kLastSignInDriverKey = 'opstation_last_signin_driver';
const _kLoginLangKey = 'driver.login.lang';

Future<bool> lastSignInWasDriver() async {
  try {
    return (await SharedPreferences.getInstance())
            .getBool(kLastSignInDriverKey) ??
        false;
  } catch (_) {
    return false;
  }
}

Future<void> rememberSignInRole({required bool driver}) async {
  try {
    await (await SharedPreferences.getInstance())
        .setBool(kLastSignInDriverKey, driver);
  } catch (_) {}
}

/// Before anyone is signed in the language is a phone setting (the driver's own choice is read again
/// after sign-in).
class _LoginLang extends DriverLangController {
  final DriverLang initial;
  _LoginLang(this.initial);
  @override
  DriverLang build() => initial;
  @override
  Future<void> set(DriverLang lang) async {
    state = lang;
  }
}

class DriverLoginLook extends StatefulWidget {
  final bool loading;
  final bool pinReady;
  final bool pinMode;
  final bool remember;
  final bool obscure;
  final TextEditingController email;
  final TextEditingController password;
  final TextEditingController pin;
  final GlobalKey<FormState> formKey;
  final VoidCallback onSubmit;
  final VoidCallback onSubmitPin;
  final VoidCallback onForgot;
  final VoidCallback onBack;
  final VoidCallback onToggleObscure;
  final ValueChanged<bool> onRemember;
  final ValueChanged<bool> onPinMode;
  final Widget version;
  const DriverLoginLook({
    super.key,
    required this.loading,
    required this.pinReady,
    required this.pinMode,
    required this.remember,
    required this.obscure,
    required this.email,
    required this.password,
    required this.pin,
    required this.formKey,
    required this.onSubmit,
    required this.onSubmitPin,
    required this.onForgot,
    required this.onBack,
    required this.onToggleObscure,
    required this.onRemember,
    required this.onPinMode,
    required this.version,
  });

  @override
  State<DriverLoginLook> createState() => _DriverLoginLookState();
}

class _DriverLoginLookState extends State<DriverLoginLook> {
  DriverLang _lang = DriverLang.both;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) {
      final v = p.getString(_kLoginLangKey);
      final l = DriverLang.values.where((e) => e.name == v);
      if (l.isNotEmpty && mounted) setState(() => _lang = l.first);
    }).catchError((_) {});
  }

  Future<void> _nextLang() async {
    final next = switch (_lang) {
      DriverLang.both => DriverLang.urdu,
      DriverLang.urdu => DriverLang.english,
      DriverLang.english => DriverLang.both,
    };
    setState(() => _lang = next);
    try {
      await (await SharedPreferences.getInstance())
          .setString(_kLoginLangKey, next.name);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    return ProviderScope(
      key: ValueKey(_lang),
      overrides: [
        driverLangProvider.overrideWith(() => _LoginLang(_lang)),
      ],
      child: _Inner(host: widget, lang: _lang, onLang: _nextLang),
    );
  }
}

class _Inner extends ConsumerWidget {
  final DriverLoginLook host;
  final DriverLang lang;
  final VoidCallback onLang;
  const _Inner({required this.host, required this.lang, required this.onLang});

  Widget _dots(BuildContext context) => ValueListenableBuilder<TextEditingValue>(
        valueListenable: host.pin,
        builder: (_, v, __) => Row(
          mainAxisAlignment: MainAxisAlignment.center,
          textDirection: TextDirection.ltr,
          children: [
            for (var i = 0; i < 4; i++)
              Container(
                width: 22,
                height: 22,
                margin: const EdgeInsets.symmetric(horizontal: 9),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: i < v.text.length ? DC.blue : Colors.transparent,
                  border: Border.all(color: DC.blue, width: 2.5),
                ),
              ),
          ],
        ),
      );

  void _press(String k) {
    HapticFeedback.selectionClick();
    final t = host.pin.text;
    if (k == 'del') {
      if (t.isNotEmpty) host.pin.text = t.substring(0, t.length - 1);
      return;
    }
    if (t.length >= 4 || host.loading) return;
    host.pin.text = t + k;
    if (host.pin.text.length == 4) host.onSubmitPin();
  }

  Widget _keypad() {
    Widget key(String label, {Widget? child}) => Expanded(
          child: Padding(
            padding: const EdgeInsets.all(5),
            child: SizedBox(
              height: 64,
              child: ElevatedButton(
                onPressed: host.loading ? null : () => _press(label),
                style: ElevatedButton.styleFrom(
                  backgroundColor: DC.card,
                  foregroundColor: DC.ink,
                  elevation: 0,
                  padding: EdgeInsets.zero,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                      side: BorderSide(color: DC.grey, width: 1.5)),
                ),
                child: child ??
                    Text(label,
                        style: const TextStyle(
                            fontSize: 30, fontWeight: FontWeight.w800)),
              ),
            ),
          ),
        );
    return Ltr(
      child: Column(children: [
        Row(children: [key('1'), key('2'), key('3')]),
        Row(children: [key('4'), key('5'), key('6')]),
        Row(children: [key('7'), key('8'), key('9')]),
        Row(children: [
          const Expanded(child: SizedBox()),
          key('0'),
          key('del', child: const Icon(Icons.backspace, size: 28)),
        ]),
      ]),
    );
  }

  Widget _field(TextEditingController c, String hint, IconData icon,
      {bool obscure = false,
      Widget? suffix,
      TextInputType? type,
      String? Function(String?)? validator,
      TextInputAction? action,
      ValueChanged<String>? onSubmit}) {
    return TextFormField(
      controller: c,
      obscureText: obscure,
      keyboardType: type,
      textInputAction: action,
      onFieldSubmitted: onSubmit,
      textDirection: TextDirection.ltr,
      style: TextStyle(color: DC.ink, fontSize: 20),
      validator: validator,
      decoration: InputDecoration(
        hintText: hint,
        hintStyle: TextStyle(color: DC.mute),
        filled: true,
        fillColor: DC.card,
        prefixIcon: Icon(icon, size: 26, color: DC.ink),
        suffixIcon: suffix,
        contentPadding: const EdgeInsets.symmetric(vertical: 16),
        border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(16),
            borderSide: BorderSide.none),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    DC.sync(context);
    final langName = switch (lang) {
      DriverLang.both => 'اردو + English',
      DriverLang.urdu => 'اردو',
      DriverLang.english => 'English',
    };
    return DriverScope(
      child: DriverDir(
        child: Scaffold(
          backgroundColor: DC.bg,
          body: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 440),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                  child: Form(
                    key: host.formKey,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(children: [
                          SizedBox(
                            width: 48,
                            height: 48,
                            child: IconButton(
                              icon: Icon(Icons.arrow_back,
                                  size: 26, color: DC.ink),
                              onPressed: host.loading ? null : host.onBack,
                            ),
                          ),
                          const Spacer(),
                          SizedBox(
                            height: 48,
                            child: TextButton.icon(
                              onPressed: onLang,
                              icon: Icon(Icons.translate,
                                  size: 24, color: DC.ink),
                              label: Text(langName,
                                  style: TextStyle(
                                      fontFamily: lang == DriverLang.english
                                          ? null
                                          : kUrduFont,
                                      fontSize: 16,
                                      fontWeight: FontWeight.w700,
                                      color: DC.ink)),
                            ),
                          ),
                        ]),
                        const SizedBox(height: 6),
                        Icon(Icons.local_shipping, size: 56, color: DC.blue),
                        const SizedBox(height: 10),
                        Bi.w(host.pinMode ? 'enterpin' : 'signinbtn',
                            color: DC.ink,
                            urSize: 24,
                            enSize: 14,
                            align: TextAlign.center),
                        const SizedBox(height: 18),
                        if (host.pinMode) ...[
                          _dots(context),
                          const SizedBox(height: 16),
                          if (host.loading)
                            const Padding(
                              padding: EdgeInsets.all(8),
                              child:
                                  Center(child: CircularProgressIndicator()),
                            ),
                          _keypad(),
                          const SizedBox(height: 6),
                          SizedBox(
                            height: 48,
                            child: TextButton(
                              onPressed: host.loading
                                  ? null
                                  : () => host.onPinMode(false),
                              child: Bi.w('usepass',
                                  color: DC.blue,
                                  urSize: 18,
                                  enSize: 11,
                                  align: TextAlign.center),
                            ),
                          ),
                        ] else ...[
                          _field(host.email, 'Email', Icons.mail_outline,
                              type: TextInputType.emailAddress,
                              action: TextInputAction.next,
                              validator: (v) {
                                if (v == null || v.trim().isEmpty) {
                                  return 'Enter your email';
                                }
                                if (!v.contains('@')) return 'Invalid email';
                                return null;
                              }),
                          const SizedBox(height: 12),
                          _field(host.password, 'Password', Icons.lock_outline,
                              obscure: host.obscure,
                              action: TextInputAction.done,
                              onSubmit: (_) => host.onSubmit(),
                              suffix: IconButton(
                                icon: Icon(
                                    host.obscure
                                        ? Icons.visibility_outlined
                                        : Icons.visibility_off_outlined,
                                    size: 26,
                                    color: DC.ink),
                                onPressed: host.onToggleObscure,
                              ),
                              validator: (v) => (v == null || v.isEmpty)
                                  ? 'Enter your password'
                                  : null),
                          const SizedBox(height: 6),
                          Row(children: [
                            SizedBox(
                              width: 48,
                              height: 48,
                              child: Checkbox(
                                value: host.remember,
                                onChanged: (v) => host.onRemember(v ?? true),
                              ),
                            ),
                            Expanded(
                                child: Bi.w('remember',
                                    color: DC.ink, urSize: 17, enSize: 11)),
                            SizedBox(
                              height: 48,
                              child: TextButton(
                                onPressed: host.onForgot,
                                child: Bi.w('forgot',
                                    color: DC.blue, urSize: 16, enSize: 11),
                              ),
                            ),
                          ]),
                          const SizedBox(height: 8),
                          SizedBox(
                            height: 56,
                            child: ElevatedButton(
                              onPressed: host.loading ? null : host.onSubmit,
                              style: ElevatedButton.styleFrom(
                                backgroundColor: DC.blue,
                                foregroundColor: Colors.white,
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(18)),
                              ),
                              child: host.loading
                                  ? const SizedBox(
                                      width: 24,
                                      height: 24,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 3,
                                          color: Colors.white))
                                  : Bi.w('signinbtn',
                                      color: Colors.white,
                                      urSize: 24,
                                      enSize: 14,
                                      align: TextAlign.center),
                            ),
                          ),
                          if (host.pinReady) ...[
                            const SizedBox(height: 6),
                            SizedBox(
                              height: 48,
                              child: TextButton(
                                onPressed: host.loading
                                    ? null
                                    : () => host.onPinMode(true),
                                child: Bi.w('usepin',
                                    color: DC.blue,
                                    urSize: 18,
                                    enSize: 11,
                                    align: TextAlign.center),
                              ),
                            ),
                          ],
                        ],
                        const SizedBox(height: 18),
                        host.version,
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
