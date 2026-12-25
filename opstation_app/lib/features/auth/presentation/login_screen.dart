import '../../../shared/widgets/app_version_label.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/database/app_database_provider.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/services/pin_login.dart';
import '../../retailer/presentation/role_picker_screen.dart'
    show setLastLoginRole;
import '../providers/auth_controller.dart';
import '../../../shared/widgets/opstation_mark.dart';
import '../../../core/i18n/retailer_i18n.dart';
import '../../driver/ui/driver_i18n.dart' show kUrduFont;

class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  final _emailCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();
  final _formKey = GlobalKey<FormState>();
  bool _obscure = true;
  bool _rememberMe = true;
  bool _pinMode = false, _pinReady = false;
  final _pinCtrl = TextEditingController();

  static const _kRememberKey = 'opstation_remember_me';

  @override
  void initState() {
    super.initState();
    _loadRemember();
    PinLogin.ready().then((v) {
      if (mounted)
        setState(() {
          _pinReady = v;
          _pinMode = v;
        });
    });
  }

  Future<void> _loadRemember() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() => _rememberMe = prefs.getBool(_kRememberKey) ?? true);
  }

  Future<void> _setRemember(bool v) async {
    setState(() => _rememberMe = v);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kRememberKey, v);
  }

  @override
  void dispose() {
    _emailCtrl.dispose();
    _passwordCtrl.dispose();
    _pinCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    await ref.read(authControllerProvider.notifier).signIn(
          email: _emailCtrl.text,
          password: _passwordCtrl.text,
          rememberMe: _rememberMe,
        );
    // Errors surface via the ref.listen in build(); no need to read here, and
    // reading after the await was unreliable (the screen could be unmounted).
    // A good password sign-in lets this phone use the PIN next time (if the person has one).
    try {
      if (ref.read(authControllerProvider).valueOrNull != null)
        PinLogin.registerThisPhone();
    } catch (_) {}
  }

  Future<void> _submitPin() async {
    final pin = _pinCtrl.text.trim();
    if (!RegExp(r'^\d{4}$').hasMatch(pin)) return;
    await ref.read(authControllerProvider.notifier).signInWithPin(pin);
    if (mounted) _pinCtrl.clear();
  }

  void _showForgotPassword() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => _ForgotPasswordSheet(
        prefillEmail: _emailCtrl.text.trim(),
      ),
    );
  }

  void _pinKey(String k) {
    if (ref.read(authControllerProvider).isLoading) return;
    HapticFeedback.selectionClick();
    final t = _pinCtrl.text;
    if (k == 'del') {
      if (t.isNotEmpty)
        setState(() => _pinCtrl.text = t.substring(0, t.length - 1));
      return;
    }
    if (t.length >= 4) return;
    setState(() => _pinCtrl.text = t + k);
    if (_pinCtrl.text.length == 4)
      _submitPin(); // the fourth digit signs in by itself
  }

  @override
  Widget build(BuildContext context) {
    // Surface auth failures (wrong password, disabled org, data-load errors)
    // as a snackbar. Lives here so it fires whenever the auth state flips to
    // error, independent of _submit's mount timing.
    ref.listen(authControllerProvider, (prev, next) {
      if (next.hasError && !next.isLoading) {
        final msg = _friendlyLoginError(next.error);
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(
            content: Text(msg),
            backgroundColor: AppColors.danger,
          ));
      }
    });
    final auth = ref.watch(authControllerProvider);
    final loading = auth.isLoading;

    // One neutral screen for every staff role. Same language as the first screen (English / Urdu);
    // Urdu runs right to left, while email, password and PIN are always typed left to right.
    return RetailerLocaleScope(
      child: Builder(builder: (context) {
        final t = T.of(context);
        final theme = Theme.of(context);
        final urdu = t.isUrdu;
        final muted = theme.hintColor;

        TextStyle ts({double size = 15, FontWeight? w, Color? color}) =>
            TextStyle(
              fontSize: size,
              fontWeight: w,
              color: color,
              fontFamily: urdu ? kUrduFont : null,
              height: urdu ? 1.7 : null,
            );

        Widget label(String text) => Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(text, style: ts(size: 14, w: FontWeight.w700)),
            );

        OutlineInputBorder border(Color c, [double w = 1]) =>
            OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: BorderSide(color: c, width: w),
            );

        InputDecoration deco({required IconData icon, Widget? suffix}) =>
            InputDecoration(
              filled: true,
              fillColor: theme.colorScheme.surface,
              constraints: const BoxConstraints(minHeight: 52),
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
              prefixIcon: Icon(icon, size: 22, color: muted),
              suffixIcon: suffix,
              enabledBorder: border(theme.dividerColor),
              border: border(theme.dividerColor),
              focusedBorder: border(AppColors.primary, 1.8),
              errorBorder: border(AppColors.danger),
              focusedErrorBorder: border(AppColors.danger, 1.8),
              errorStyle: ts(size: 12.5, color: AppColors.danger),
            );

        final header = <Widget>[
          const SizedBox(height: 6),
          const Center(child: OpstationLogoTile(size: 56)),
          const SizedBox(height: 14),
          Text(t.staffSignIn,
              textAlign: TextAlign.center,
              style: ts(size: 22, w: FontWeight.w800)),
          const SizedBox(height: 4),
          Text(t.staffSub,
              textAlign: TextAlign.center, style: ts(size: 14, color: muted)),
          const SizedBox(height: 24),
        ];

        Widget pinKey(String k) => Expanded(
              child: Padding(
                padding: const EdgeInsets.all(5),
                child: SizedBox(
                  height: 58,
                  child: OutlinedButton(
                    onPressed: loading ? null : () => _pinKey(k),
                    style: OutlinedButton.styleFrom(
                      padding: EdgeInsets.zero,
                      backgroundColor: theme.colorScheme.surface,
                      foregroundColor: theme.colorScheme.onSurface,
                      side: BorderSide(color: theme.dividerColor),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14)),
                    ),
                    child: k == 'del'
                        ? const Icon(Icons.backspace_outlined, size: 24)
                        : Text(k,
                            style: const TextStyle(
                                fontSize: 26, fontWeight: FontWeight.w700)),
                  ),
                ),
              ),
            );

        Widget pinBody() => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(t.enterPin,
                    textAlign: TextAlign.center,
                    style: ts(size: 17, w: FontWeight.w700)),
                const SizedBox(height: 16),
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      for (var i = 0; i < 4; i++)
                        Container(
                          width: 20,
                          height: 20,
                          margin: const EdgeInsets.symmetric(horizontal: 9),
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: i < _pinCtrl.text.length
                                ? AppColors.primary
                                : Colors.transparent,
                            border:
                                Border.all(color: AppColors.primary, width: 2),
                          ),
                        ),
                    ],
                  ),
                ),
                SizedBox(
                  height: 34,
                  child: loading
                      ? const Center(
                          child: SizedBox(
                              width: 20,
                              height: 20,
                              child:
                                  CircularProgressIndicator(strokeWidth: 2.5)))
                      : null,
                ),
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: Column(children: [
                    Row(children: [pinKey('1'), pinKey('2'), pinKey('3')]),
                    Row(children: [pinKey('4'), pinKey('5'), pinKey('6')]),
                    Row(children: [pinKey('7'), pinKey('8'), pinKey('9')]),
                    Row(children: [
                      const Expanded(child: SizedBox()),
                      pinKey('0'),
                      pinKey('del')
                    ]),
                  ]),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  height: 48,
                  child: TextButton(
                    onPressed: loading
                        ? null
                        : () => setState(() {
                              _pinCtrl.clear();
                              _pinMode = false;
                            }),
                    child: Text(t.useEmailPassword,
                        style: ts(size: 15, w: FontWeight.w600)),
                  ),
                ),
              ],
            );

        Widget formBody() => AutofillGroup(
              child: Form(
                key: _formKey,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    label(t.email),
                    TextFormField(
                      controller: _emailCtrl,
                      keyboardType: TextInputType.emailAddress,
                      autofillHints: const [AutofillHints.email],
                      textInputAction: TextInputAction.next,
                      textDirection: TextDirection.ltr,
                      textAlign: TextAlign.left,
                      style: const TextStyle(fontSize: 16),
                      decoration: deco(icon: Icons.mail_outline),
                      validator: (v) {
                        if (v == null || v.trim().isEmpty) return t.enterEmail;
                        if (!v.contains('@')) return t.invalidEmail;
                        return null;
                      },
                    ),
                    const SizedBox(height: 16),
                    label(t.password),
                    TextFormField(
                      controller: _passwordCtrl,
                      obscureText: _obscure,
                      autofillHints: const [AutofillHints.password],
                      textInputAction: TextInputAction.done,
                      onFieldSubmitted: (_) => _submit(),
                      textDirection: TextDirection.ltr,
                      textAlign: TextAlign.left,
                      style: const TextStyle(fontSize: 16),
                      decoration: deco(
                        icon: Icons.lock_outline,
                        suffix: IconButton(
                          icon: Icon(
                              _obscure
                                  ? Icons.visibility_outlined
                                  : Icons.visibility_off_outlined,
                              size: 22,
                              color: muted),
                          onPressed: () => setState(() => _obscure = !_obscure),
                        ),
                      ),
                      validator: (v) =>
                          (v == null || v.isEmpty) ? t.enterPassword : null,
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () => _setRemember(!_rememberMe),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(minHeight: 48),
                            child:
                                Row(mainAxisSize: MainAxisSize.min, children: [
                              Checkbox(
                                  value: _rememberMe,
                                  onChanged: (v) => _setRemember(v ?? true)),
                              Text(t.rememberMe, style: ts(size: 14.5)),
                              const SizedBox(width: 6),
                            ]),
                          ),
                        ),
                        TextButton(
                          onPressed: _showForgotPassword,
                          style: TextButton.styleFrom(
                              minimumSize: const Size(48, 48),
                              foregroundColor: AppColors.primary),
                          child: Text(t.forgotPassword,
                              style: ts(size: 14.5, w: FontWeight.w600)),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      height: 54,
                      child: FilledButton(
                        onPressed: loading ? null : _submit,
                        style: FilledButton.styleFrom(
                          backgroundColor: AppColors.primary,
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14)),
                        ),
                        child: loading
                            ? const SizedBox(
                                width: 22,
                                height: 22,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2.5, color: Colors.white))
                            : Text(t.signInBtn,
                                style: ts(
                                    size: 17,
                                    w: FontWeight.w700,
                                    color: Colors.white)),
                      ),
                    ),
                    if (_pinReady) ...[
                      const SizedBox(height: 14),
                      Row(children: [
                        const Expanded(child: Divider()),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child:
                              Text(t.orWord, style: ts(size: 13, color: muted)),
                        ),
                        const Expanded(child: Divider()),
                      ]),
                      const SizedBox(height: 14),
                      SizedBox(
                        height: 54,
                        child: OutlinedButton.icon(
                          onPressed: loading
                              ? null
                              : () => setState(() {
                                    _pinCtrl.clear();
                                    _pinMode = true;
                                  }),
                          icon: const Icon(Icons.dialpad, size: 22),
                          label: Text(t.signInWithPin,
                              style: ts(size: 16, w: FontWeight.w700)),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: AppColors.primary,
                            side: BorderSide(
                                color: theme.dividerColor, width: 1.4),
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(14)),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            );

        return Scaffold(
          body: Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  AppColors.primary.withValues(alpha: 0.07),
                  Colors.transparent
                ],
                stops: const [0.0, 0.45],
              ),
            ),
            child: SafeArea(
              child: Column(children: [
                // Fixed top bar: back at the start, language at the end.
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 4, 16, 0),
                  child: Row(children: [
                    SizedBox(
                      width: 48,
                      height: 48,
                      child: IconButton(
                        tooltip:
                            MaterialLocalizations.of(context).backButtonTooltip,
                        icon: const Icon(Icons.arrow_back),
                        onPressed: loading
                            ? null
                            : () async {
                                await setLastLoginRole(null);
                                if (context.mounted) context.go('/');
                              },
                      ),
                    ),
                    const Spacer(),
                    const LanguageToggle(),
                  ]),
                ),
                Expanded(
                  child: SingleChildScrollView(
                    keyboardDismissBehavior:
                        ScrollViewKeyboardDismissBehavior.onDrag,
                    padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 440),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            ...header,
                            if (_pinMode) pinBody() else formBody(),
                            const SizedBox(height: 28),
                            const AppVersionLabel(align: TextAlign.center),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ]),
            ),
          ),
        );
      }),
    );
  }
}

// ---- Forgot password bottom sheet -------------------------------------

class _ForgotPasswordSheet extends ConsumerStatefulWidget {
  final String prefillEmail;
  const _ForgotPasswordSheet({required this.prefillEmail});

  @override
  ConsumerState<_ForgotPasswordSheet> createState() =>
      _ForgotPasswordSheetState();
}

class _ForgotPasswordSheetState extends ConsumerState<_ForgotPasswordSheet> {
  final _emailCtrl = TextEditingController();
  bool _loading = false;
  _LookupResult? _result;

  @override
  void initState() {
    super.initState();
    _emailCtrl.text = widget.prefillEmail;
  }

  @override
  void dispose() {
    _emailCtrl.dispose();
    super.dispose();
  }

  Future<void> _lookup() async {
    final email = _emailCtrl.text.trim().toLowerCase();
    if (email.isEmpty || !email.contains('@')) {
      setState(() => _result = _LookupResult.invalidEmail);
      return;
    }
    setState(() {
      _loading = true;
      _result = null;
    });
    try {
      final db = ref.read(appDatabaseProvider);
      final row = await (db.select(db.users)
            ..where((u) => u.email.equals(email)))
          .getSingleOrNull();
      if (!mounted) return;
      if (row == null) {
        setState(() {
          _loading = false;
          _result = _LookupResult.notFound;
        });
        return;
      }
      // Superadmin: show default credential hint.
      if (row.role == 'superAdmin') {
        setState(() {
          _loading = false;
          _result = _LookupResult.isSuperAdmin;
        });
        return;
      }
      setState(() {
        _loading = false;
        _result = _LookupResult.contactAdmin;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _result = _LookupResult.error;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final keyboard = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(24, 24, 24, 24 + keyboard),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Forgot password',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.close),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
          const SizedBox(height: 4),
          const Text(
            'Enter your email to find your account.',
            style: TextStyle(color: AppColors.textSecondaryLight, fontSize: 13),
          ),
          const SizedBox(height: 20),
          TextField(
            controller: _emailCtrl,
            keyboardType: TextInputType.emailAddress,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _lookup(),
            decoration: const InputDecoration(
              hintText: 'Email address',
              prefixIcon: Icon(Icons.mail_outline),
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              onPressed: _loading ? null : _lookup,
              child: _loading
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.white),
                    )
                  : const Text('Find my account'),
            ),
          ),
          if (_result != null) ...[
            const SizedBox(height: 16),
            _ResultCard(result: _result!),
          ],
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}

enum _LookupResult { notFound, contactAdmin, isSuperAdmin, invalidEmail, error }

class _ResultCard extends StatelessWidget {
  final _LookupResult result;
  const _ResultCard({required this.result});

  @override
  Widget build(BuildContext context) {
    final (bg, fg, icon, title, body) = switch (result) {
      _LookupResult.invalidEmail => (
          AppColors.dangerLight,
          AppColors.dangerDark,
          Icons.error_outline,
          'Invalid email',
          'Please enter a valid email address.',
        ),
      _LookupResult.notFound => (
          AppColors.dangerLight,
          AppColors.dangerDark,
          Icons.person_off_outlined,
          'Account not found',
          'No account is registered with this email. Check for typos or contact your organization admin.',
        ),
      _LookupResult.contactAdmin => (
          AppColors.primaryLight,
          AppColors.primaryDark,
          Icons.admin_panel_settings_outlined,
          'Contact your admin',
          'Your account exists. To reset your password, ask your organization administrator to issue a new one from the Team screen. They can reset it and share the temporary password with you.',
        ),
      _LookupResult.isSuperAdmin => (
          AppColors.warningLight,
          AppColors.warningDark,
          Icons.shield_outlined,
          'Super admin account',
          'This is the system super admin account. The default password is opstation123. If you changed it and forgot it, it can only be recovered by resetting the app data.',
        ),
      _LookupResult.error => (
          AppColors.dangerLight,
          AppColors.dangerDark,
          Icons.error_outline,
          'Something went wrong',
          'Could not look up the account. Please try again.',
        ),
    };

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: fg, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: TextStyle(
                        color: fg, fontWeight: FontWeight.w700, fontSize: 14)),
                const SizedBox(height: 4),
                Text(body, style: TextStyle(color: fg, fontSize: 13)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Sign-in errors in plain words — never a raw technical message.
String _friendlyLoginError(Object? e) {
  final raw = (e ?? '').toString().replaceFirst('Exception: ', '').trim();
  final l = raw.toLowerCase();
  if (l.contains('timeout') ||
      l.contains('timed out') ||
      l.contains('future not completed')) {
    return 'The internet is too slow or not working. Check your connection and try again.';
  }
  if (l.contains('socketexception') ||
      l.contains('failed host lookup') ||
      l.contains('network is unreachable') ||
      l.contains('connection refused') ||
      l.contains('connection reset') ||
      l.contains('clientexception') ||
      l.contains('handshake')) {
    return 'Could not reach the server. Check your internet and try again.';
  }
  if (l.contains('invalid login credentials'))
    return 'Wrong email or password.';
  if (raw.isEmpty) return 'Sign in failed. Please try again.';
  return raw;
}
