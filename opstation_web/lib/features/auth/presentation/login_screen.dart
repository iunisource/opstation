import 'dart:async';
import 'dart:html' as html;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../auth_controller.dart';
import '../../../core/auth/web_pin_login.dart';
import '../../../core/auth/session_diagnostics.dart';
import '../../../core/theme/app_theme.dart';
import 'signup_wizard_screen.dart';
import 'package:opstation_web/core/widgets/brand_logo.dart';
import 'login_shell.dart';
import 'login_video_api.dart';

/// Destination for the "Partner Retailer Portal" button.
/// Opened in the same tab; swap for any URL (in-app hash route or external).
const String _kRetailerLoginUrl = 'https://opstation-f06c7.web.app/#/r/login';

class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key});
  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  final _emailCtrl = TextEditingController();
  final _passCtrl = TextEditingController();
  final _emailFocus = FocusNode();
  final _passFocus = FocusNode();
  bool _obscure = true;
  bool _rememberMe = true;
  // PIN sign-in (browsers that already signed in once with the password and have a PIN).
  bool _pinMode = false, _pinReady = false;
  final _pinCtrl = TextEditingController();
  final _pinFocus = FocusNode();

  static const _kRememberKey = 'opstation_web_remember_me';
  static const _ink = Color(0xFF111827);

  // Rotating headline word on the brand panel.
  static const _rotWords = ['trading.', 'distribution.', 'manufacturing.', 'retail.', 'your empire.'];
  // A ValueNotifier, not setState: rebuilding the whole screen every 2.6 s
  // while the browser autofilled / the user typed left the password field
  // hard to edit at times.
  final _rotIndex = ValueNotifier<int>(0);
  final _videoCtl = LoginVideoController(); // pause / play for the background video
  Timer? _rotTimer;

  // Shown above the form: the computer clock is wrong, and/or the last session
  // ended on its own (not by pressing Log out).
  Duration? _skew;
  DateTime? _droppedAt;

  Future<void> _diagnose() async {
    final dropped = SessionDiagnostics.takeUnexpectedSignOut();
    final skew = await SessionDiagnostics.clockSkew();
    if (!mounted) return;
    setState(() {
      _droppedAt = dropped;
      _skew = (skew != null && skew.abs() > const Duration(minutes: 2)) ? skew : null;
    });
  }

  Widget _diagnosticBanner() {
    if (_skew == null && _droppedAt == null) return const SizedBox.shrink();
    final clock = _skew != null;
    final now = DateTime.now();
    final text = clock
        ? 'This computer\'s clock is ${SessionDiagnostics.describe(_skew!)} (it shows '
          '${now.day}/${now.month}/${now.year} ${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}). '
          'Sign-in will drop after a few seconds until it is fixed. In Windows: Settings → Time & language → '
          'Date & time → turn on "Set time automatically" and "Set time zone automatically", then press "Sync now".'
        : 'You were signed out because your session ended unexpectedly (not by pressing Log out). '
          'If this keeps happening, check this computer\'s date, time and time zone, then sign in again.';
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 18),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Color.alphaBlend((clock ? AppTheme.danger : Colors.orange).withOpacity(0.10), Colors.white.withOpacity(0.94)),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: (clock ? AppTheme.danger : Colors.orange).withOpacity(0.4)),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(clock ? Icons.schedule : Icons.info_outline, size: 18, color: clock ? AppTheme.danger : Colors.orange.shade800),
        const SizedBox(width: 10),
        Expanded(child: Text(text, style: const TextStyle(fontSize: 12.5, height: 1.4, color: _ink))),
      ]),
    );
  }

  @override
  void initState() {
    super.initState();
    _loadRemember();
    _diagnose();
    WebPinLogin.ready().then((v) { if (mounted && v) setState(() { _pinReady = true; _pinMode = true; }); });
    // Browser-autofilled text sometimes arrives without a caret, so the field
    // won't take edits until clicked again. Put the caret at the end on focus.
    void caretToEnd(FocusNode f, TextEditingController c) {
      f.addListener(() {
        if (!f.hasFocus) return;
        final sel = c.selection;
        if (!sel.isValid || sel.end > c.text.length) {
          c.selection = TextSelection.collapsed(offset: c.text.length);
        }
      });
    }
    caretToEnd(_emailFocus, _emailCtrl);
    caretToEnd(_passFocus, _passCtrl);
    // If this screen was rebuilt mid-sign-in, finish a pending org choice.
    WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _maybeRunOrgChoice(); });
    _rotTimer = Timer.periodic(const Duration(milliseconds: 2600), (_) {
      if (mounted) _rotIndex.value = (_rotIndex.value + 1) % _rotWords.length;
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

  Future<void> _forgotPassword() async {
    final email = _emailCtrl.text.trim();
    if (email.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Enter your email above first, then tap Forgot password.'),
          backgroundColor: AppTheme.danger,
          behavior: SnackBarBehavior.floating,
        ),
      );
      _emailFocus.requestFocus();
      return;
    }
    try {
      await Supabase.instance.client.auth.resetPasswordForEmail(
        email,
        redirectTo: 'https://opstation-f06c7.web.app',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Password reset link sent to $email. Check your inbox (and spam).'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Could not send reset link: ${e.toString().split("\n").first}'),
          backgroundColor: AppTheme.danger,
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  @override
  void dispose() {
    _rotTimer?.cancel();
    _emailCtrl.dispose();
    _passCtrl.dispose();
    _emailFocus.dispose();
    _passFocus.dispose();
    _pinCtrl.dispose();
    _pinFocus.dispose();
    _rotIndex.dispose();
    _videoCtl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_emailCtrl.text.trim().isEmpty || _passCtrl.text.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Email and password are required'),
          backgroundColor: AppTheme.danger,
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    await ref.read(authControllerProvider.notifier).signIn(
          email: _emailCtrl.text,
          password: _passCtrl.text,
          rememberMe: _rememberMe,
        );
    if (!mounted) return; // a rebuilt login screen picks up the org choice itself

    // Multi-org login → ask which org to enter before finishing.
    await _maybeRunOrgChoice();
    if (!mounted) return;

    final err = ref.read(authControllerProvider).error;
    if (err != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(err.toString()),
          backgroundColor: AppTheme.danger,
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  Future<void> _submitPin() async {
    final pin = _pinCtrl.text.trim();
    if (!RegExp(r'^\d{4}$').hasMatch(pin)) return;
    await ref.read(authControllerProvider.notifier).signInWithPin(pin);
    if (!mounted) return;
    _pinCtrl.clear();
    await _maybeRunOrgChoice();
    if (!mounted) return;
    final err = ref.read(authControllerProvider).error;
    if (err != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(err.toString().replaceFirst('Exception: ', '')),
          backgroundColor: AppTheme.danger,
          behavior: SnackBarBehavior.floating,
        ),
      );
      _pinFocus.requestFocus();
    }
  }

  /// The PIN version of the sign-in, in the same frame (card, phone sheet or top bar) as the password one.
  Widget _pinPanel(bool isLoading, LoginFormFrame frame) {
    const ink = _ink;
    const sec = AppTheme.textSecondary;
    final field = TextField(
      controller: _pinCtrl,
      focusNode: _pinFocus,
      autofocus: true,
      obscureText: true,
      keyboardType: TextInputType.number,
      maxLength: 4,
      textAlign: TextAlign.center,
      enabled: !isLoading,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      onChanged: (v) { if (v.length == 4 && !isLoading) _submitPin(); },
      onSubmitted: (_) => _submitPin(),
      style: const TextStyle(fontSize: 26, letterSpacing: 14, color: ink, fontWeight: FontWeight.w700),
      decoration: InputDecoration(
        hintText: '••••',
        hintStyle: const TextStyle(color: sec, fontSize: 26, letterSpacing: 14),
        counterText: '',
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
        filled: true,
        fillColor: const Color(0xFFFAFBFC),
        border: _border(),
        enabledBorder: _border(),
        focusedBorder: _border(AppTheme.primary).copyWith(borderSide: const BorderSide(color: AppTheme.primary, width: 1.5)),
      ),
    );
    final go = ElevatedButton(
      onPressed: isLoading ? null : _submitPin,
      style: ElevatedButton.styleFrom(
        backgroundColor: AppTheme.primary,
        foregroundColor: Colors.white,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        disabledBackgroundColor: AppTheme.primary.withOpacity(0.5),
      ),
      child: isLoading
          ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
          : const Text('Sign in with PIN', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
    );
    final back = TextButton(
      onPressed: isLoading ? null : () => setState(() => _pinMode = false),
      child: const Text('Use email and password', style: TextStyle(fontSize: 13, color: AppTheme.primary, fontWeight: FontWeight.w600)),
    );
    if (frame == LoginFormFrame.bar) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(48, 14, 48, 12),
        decoration: BoxDecoration(
          color: Colors.white,
          boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.28), blurRadius: 30, offset: const Offset(0, 8))],
        ),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          _diagnosticBanner(),
          Row(children: [
            SizedBox(
              width: 170,
              child: _HomeLink(child: Row(mainAxisSize: MainAxisSize.min, children: const [
                BrandLogo(size: 38),
                SizedBox(width: 10),
                Text('Opstation', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: ink)),
              ])),
            ),
            const SizedBox(width: 28),
            const Text('Enter your PIN', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: ink)),
            const SizedBox(width: 14),
            SizedBox(width: 200, child: field),
            const SizedBox(width: 12),
            SizedBox(height: 48, width: 170, child: go),
            const SizedBox(width: 12),
            back,
          ]),
        ]),
      );
    }
    final sheet = frame == LoginFormFrame.sheet;
    return Container(
      decoration: BoxDecoration(
        color: Colors.white.withOpacity(0.97),
        borderRadius: sheet ? const BorderRadius.vertical(top: Radius.circular(24)) : BorderRadius.circular(20),
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.4), blurRadius: 60, offset: const Offset(0, 24))],
      ),
      child: SingleChildScrollView(
        padding: sheet ? const EdgeInsets.fromLTRB(24, 28, 24, 24) : const EdgeInsets.fromLTRB(40, 36, 40, 32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _diagnosticBanner(),
            const Text('Welcome back',
                style: TextStyle(fontSize: 28, fontWeight: FontWeight.w800, height: 1.1, letterSpacing: -0.5, color: ink)),
            const SizedBox(height: 8),
            const Text('Enter your 4-digit PIN', style: TextStyle(color: sec, fontSize: 14)),
            const SizedBox(height: 28),
            field,
            const SizedBox(height: 18),
            SizedBox(height: 50, child: go),
            const SizedBox(height: 10),
            Center(child: back),
          ]),
        ),
      ),
    );
  }

  // Only one org picker at a time, across login-screen rebuilds.
  static bool _orgPickerOpen = false;

  /// Multi-org login: show the org picker if a choice is pending. Safe to call
  /// from several places — the login screen can be torn down and rebuilt by
  /// the router while signIn() is in flight, and the NEW instance must still
  /// finish the choice (otherwise the sign-in is silently dropped and the user
  /// lands back on an empty login page).
  Future<void> _maybeRunOrgChoice() async {
    final pending = ref.read(pendingOrgChoiceProvider);
    if (pending == null || pending.length < 2 || _orgPickerOpen) return;
    _orgPickerOpen = true;
    try {
      final chosen = await _pickOrg(pending);
      final ctrl = ref.read(authControllerProvider.notifier);
      if (chosen == null) {
        await ctrl.cancelOrgChoice();
      } else {
        await ctrl.completeOrgChoice(chosen);
      }
    } finally {
      _orgPickerOpen = false;
    }
    if (!mounted) return;
    final err = ref.read(authControllerProvider).error;
    if (err != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(err.toString()),
        backgroundColor: AppTheme.danger,
        behavior: SnackBarBehavior.floating,
      ));
    }
  }

  /// Login-time org picker. Returns the chosen org_id, or null if cancelled.
  Future<String?> _pickOrg(List<Map<String, dynamic>> mems) {
    return showGeneralDialog<String>(
      context: context,
      barrierDismissible: false,
      barrierLabel: 'choose-org',
      barrierColor: Colors.black.withOpacity(0.5),
      transitionDuration: const Duration(milliseconds: 260),
      pageBuilder: (dialogCtx, __, ___) => const SizedBox.shrink(),
      transitionBuilder: (dialogCtx, anim, __, child) {
        final curved = Curves.easeOutBack.transform(anim.value.clamp(0.0, 1.0));
        return Opacity(
          opacity: anim.value.clamp(0.0, 1.0),
          child: Transform.scale(
            scale: 0.9 + 0.1 * curved,
            child: Center(
              child: Material(
                color: Colors.transparent,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 480, maxHeight: 620),
                  child: Container(
                    margin: const EdgeInsets.all(24),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(20),
                      boxShadow: [
                        BoxShadow(
                            color: Colors.black.withOpacity(0.22),
                            blurRadius: 48,
                            offset: const Offset(0, 20)),
                      ],
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _pickerHeader(),
                        Flexible(
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                            child: Column(
                              children: [
                                for (final m in mems)
                                  _OrgPickCard(
                                    orgName:
                                        (m['org_name'] as String?) ?? 'Organization',
                                    role: m['role'] as String?,
                                    onTap: () => Navigator.of(dialogCtx)
                                        .pop(m['org_id'] as String?),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: TextButton(
                              onPressed: () =>
                                  Navigator.of(dialogCtx).pop(null),
                              child: const Text('Cancel'),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  /// Branded header for the login-time org picker.
  Widget _pickerHeader() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
      decoration: const BoxDecoration(
        borderRadius: BorderRadius.only(
            topLeft: Radius.circular(20), topRight: Radius.circular(20)),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF0B1220), Color(0xFF16234A)],
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            const BrandLogo(size: 40, glow: true),
            const SizedBox(width: 12),
            const Text('Opstation',
                style: TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.w800)),
          ]),
          const SizedBox(height: 16),
          const Text('Choose your organization',
              style: TextStyle(
                  color: Colors.white,
                  fontSize: 20,
                  fontWeight: FontWeight.w800)),
          const SizedBox(height: 6),
          Text(
            'This login has access to more than one organization. Pick one to continue — you can switch anytime from the top bar.',
            style: TextStyle(
                color: Colors.white.withOpacity(0.72),
                fontSize: 12.5,
                height: 1.45),
          ),
        ],
      ),
    );
  }

  Future<void> _openSignup() async {
    await Navigator.of(context).push(
      MaterialPageRoute(fullscreenDialog: true, builder: (_) => const SignupWizardScreen()),
    );
  }

  OutlineInputBorder _border([Color? c]) => OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: c ?? AppTheme.border),
      );

  @override
  Widget build(BuildContext context) {
    final isLoading = ref.watch(authControllerProvider).isLoading;
    // A multi-org sign-in sets the pending choice; open the picker as soon as
    // it appears, whichever login-screen instance is on screen.
    ref.listen<List<Map<String, dynamic>>?>(pendingOrgChoiceProvider, (prev, next) {
      if (next != null && next.length > 1) {
        WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _maybeRunOrgChoice(); });
      }
    });
    return Scaffold(
      backgroundColor: const Color(0xFF0B1220),
      body: LoginShell(
        controller: _videoCtl,
        logo: _brandLogoRow(),
        headline: _brandHeadline(),
        compactHeadline: _compactHeadline(),
        footer: _brandFooter(),
        retailerButton: _retailerButton,
        form: (frame) => _formPanel(isLoading, showLogo: false, frame: frame),
      ),
    );
  }

  void _openRetailerLogin() {
    html.window.open(_kRetailerLoginUrl, '_self');
  }

  // ------------------------------ brand (left side / top of a phone) ------------------------------
  // Sits on the background video (or the still picture): see LoginShell.
  Widget _brandLogoRow() =>
                Row(mainAxisSize: MainAxisSize.min, children: [
                  _HomeLink(child: Row(mainAxisSize: MainAxisSize.min, children: const [
                    BrandLogo(size: 44, glow: true),
                    SizedBox(width: 12),
                    Text('Opstation',
                        style: TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w800)),
                  ])),
                  const SizedBox(width: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.08),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: Colors.white.withOpacity(0.18)),
                    ),
                    child: const Text('ERP',
                        style: TextStyle(
                            color: Color(0xFF9DBBFA),
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 1.2)),
                  ),
                ]);

  Widget _brandHeadline() => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
                Text('PLANET\'S BEST ERP FOR TRADING & DISTRIBUTION',
                    style: TextStyle(
                        color: const Color(0xFF9DBBFA).withOpacity(0.9),
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 2.2)),
                const SizedBox(height: 16),
                const Text(
                  'Built to run',
                  style: TextStyle(
                      color: Colors.white,
                      fontSize: 46,
                      fontWeight: FontWeight.w800,
                      height: 1.08,
                      letterSpacing: -1.2),
                ),
                SizedBox(
                  height: 58,
                  child: ValueListenableBuilder<int>(
                    valueListenable: _rotIndex,
                    builder: (_, rot, __) => AnimatedSwitcher(
                    duration: const Duration(milliseconds: 450),
                    switchInCurve: Curves.easeOutCubic,
                    switchOutCurve: Curves.easeInCubic,
                    transitionBuilder: (child, anim) => FadeTransition(
                      opacity: anim,
                      child: SlideTransition(
                        position: Tween<Offset>(
                                begin: const Offset(0, 0.5), end: Offset.zero)
                            .animate(anim),
                        child: child,
                      ),
                    ),
                    child: Text(
                      _rotWords[rot],
                      key: ValueKey(rot),
                      style: const TextStyle(
                          color: Color(0xFF4B84F5),
                          fontSize: 46,
                          fontWeight: FontWeight.w800,
                          height: 1.08,
                          letterSpacing: -1.2),
                    ),
                  ),
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  'Purchase to profit, warehouse to doorstep — every branch, every book,\nlive in one place. Sign in and take the wheel.',
                  style: TextStyle(
                      color: Colors.white.withOpacity(0.82),
                      fontSize: 15.5,
                      height: 1.6,
                      fontWeight: FontWeight.w400),
                ),
                const SizedBox(height: 28),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  for (final m in const [
                    'Inventory', 'Sales', 'POS', 'Manufacturing',
                    'Financials', 'Field Sales', 'HR'
                  ])
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      decoration: BoxDecoration(
                        color: Colors.white.withOpacity(0.06),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(color: Colors.white.withOpacity(0.14)),
                      ),
                      child: Text(m,
                          style: TextStyle(
                              color: Colors.white.withOpacity(0.85),
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600)),
                    ),
                ]),
        ],
      );

  /// The short headline for a phone: no subtitle, no module tags.
  Widget _compactHeadline() => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('Built to run',
              style: TextStyle(color: Colors.white, fontSize: 36, fontWeight: FontWeight.w800, height: 1.08, letterSpacing: -0.9)),
          SizedBox(
            height: 44,
            child: ValueListenableBuilder<int>(
              valueListenable: _rotIndex,
              builder: (_, rot, __) => AnimatedSwitcher(
                duration: const Duration(milliseconds: 450),
                transitionBuilder: (child, anim) => FadeTransition(opacity: anim, child: child),
                child: Align(
                  key: ValueKey(rot),
                  alignment: Alignment.centerLeft,
                  child: Text(_rotWords[rot],
                      style: const TextStyle(color: Color(0xFF4B84F5), fontSize: 36, fontWeight: FontWeight.w800, height: 1.08, letterSpacing: -0.9)),
                ),
              ),
            ),
          ),
        ],
      );

  Widget _brandFooter() => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
                _reassurance(),
                const SizedBox(height: 8),
                Text('© 2026 Opstation · All rights reserved',
                    style: TextStyle(color: Colors.white.withOpacity(0.7), fontSize: 12)),
        ],
      );

  Widget _retailerButton(bool compact) => OutlinedButton.icon(
        onPressed: _openRetailerLogin,
        icon: const Icon(Icons.storefront_outlined, size: 18),
        label: Text(compact ? 'Retailer Portal' : 'Partner Retailer Portal'),
        style: OutlinedButton.styleFrom(
          foregroundColor: Colors.white,
          backgroundColor: Colors.transparent,
          side: const BorderSide(color: Color(0x80FFFFFF)),
          shape: const StadiumBorder(),
          minimumSize: const Size(44, 44),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
      );

  // A quiet trust line — what matters to someone signing in to run their
  // business, not a feature pitch.
  Widget _reassurance() => Row(
        children: [
          Icon(Icons.lock_outline_rounded, size: 16, color: Colors.white.withOpacity(0.7)),
          const SizedBox(width: 8),
          Text('Secured & encrypted',
              style: TextStyle(color: Colors.white.withOpacity(0.82), fontSize: 13, fontWeight: FontWeight.w500)),
          Container(
            width: 3,
            height: 3,
            margin: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(color: Colors.white.withOpacity(0.5), shape: BoxShape.circle),
          ),
          Icon(Icons.cloud_done_outlined, size: 16, color: Colors.white.withOpacity(0.7)),
          const SizedBox(width: 8),
          Text('Backed up nightly',
              style: TextStyle(color: Colors.white.withOpacity(0.82), fontSize: 13, fontWeight: FontWeight.w500)),
        ],
      );


  // ───────────────────────────── form panel (right) ─────────────────────────
  /// The sign-in as one white strip along the top of a wide screen: logo, email, password, Sign in; and a
  /// thin second line with remember-me, forgot password, sign up and the privacy link.
  Widget _barPanel(bool isLoading) {
    const ink = _ink;
    const sec = AppTheme.textSecondary;
    const link = AppTheme.primary;
    InputDecoration dec(String hint, IconData icon, {Widget? suffix}) => InputDecoration(
          hintText: hint,
          hintStyle: const TextStyle(color: sec, fontSize: 14),
          prefixIcon: Icon(icon, size: 18, color: sec),
          suffixIcon: suffix,
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
          filled: true,
          fillColor: const Color(0xFFFAFBFC),
          border: _border(),
          enabledBorder: _border(),
          focusedBorder: _border(AppTheme.primary).copyWith(borderSide: const BorderSide(color: AppTheme.primary, width: 1.5)),
        );
    TextButton small(String t, VoidCallback? f, {bool bold = false}) => TextButton(
          onPressed: f,
          style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 6), minimumSize: Size.zero, tapTargetSize: MaterialTapTargetSize.shrinkWrap),
          child: Text(t, style: TextStyle(fontSize: 12.5, color: link, fontWeight: bold ? FontWeight.w700 : FontWeight.w600)),
        );
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(48, 14, 48, 10),
      decoration: BoxDecoration(
        color: Colors.white,
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.28), blurRadius: 30, offset: const Offset(0, 8))],
      ),
      child: AutofillGroup(
        onDisposeAction: AutofillContextAction.cancel, // see the note in _formPanel
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          _diagnosticBanner(),
          Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
            SizedBox(
              width: 170,
              child: _HomeLink(child: Row(mainAxisSize: MainAxisSize.min, children: const [
                BrandLogo(size: 38),
                SizedBox(width: 10),
                Text('Opstation', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: ink)),
              ])),
            ),
            const SizedBox(width: 28),
            Expanded(
              child: TextField(
                controller: _emailCtrl,
                focusNode: _emailFocus,
                keyboardType: TextInputType.emailAddress,
                autofillHints: const [AutofillHints.email],
                textInputAction: TextInputAction.next,
                onSubmitted: (_) => _passFocus.requestFocus(),
                style: const TextStyle(fontSize: 14, color: ink),
                decoration: dec('Email  (name@company.com)', Icons.email_outlined),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: TextField(
                controller: _passCtrl,
                focusNode: _passFocus,
                obscureText: _obscure,
                autofillHints: const [AutofillHints.password],
                onSubmitted: (_) => _submit(),
                style: const TextStyle(fontSize: 14, color: ink),
                decoration: dec('Password', Icons.lock_outline,
                    suffix: IconButton(
                      icon: Icon(_obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined, size: 18, color: sec),
                      onPressed: () => setState(() => _obscure = !_obscure),
                      tooltip: _obscure ? 'Show password' : 'Hide password',
                    )),
              ),
            ),
            const SizedBox(width: 12),
            SizedBox(
              height: 48,
              width: 130,
              child: ElevatedButton(
                onPressed: isLoading ? null : _submit,
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppTheme.primary,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  disabledBackgroundColor: AppTheme.primary.withOpacity(0.5),
                ),
                child: isLoading
                    ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                    : const Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                        Text('Sign in', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                        SizedBox(width: 6),
                        Icon(Icons.arrow_forward, size: 18),
                      ]),
              ),
            ),
          ]),
          const SizedBox(height: 6),
          Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
            const SizedBox(width: 198), // lines up under the email field
            InkWell(
              onTap: () => _setRemember(!_rememberMe),
              borderRadius: BorderRadius.circular(6),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  SizedBox(
                    width: 18,
                    height: 18,
                    child: Checkbox(
                      value: _rememberMe,
                      onChanged: (v) => _setRemember(v ?? true),
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      visualDensity: VisualDensity.compact,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                      side: const BorderSide(color: sec, width: 1.5),
                    ),
                  ),
                  const SizedBox(width: 8),
                  const Text('Keep me signed in', style: TextStyle(fontSize: 12.5, color: sec)),
                ]),
              ),
            ),
            const SizedBox(width: 12),
            small('Forgot password?', isLoading ? null : _forgotPassword),
            if (_pinReady) small('Sign in with PIN', isLoading ? null : () => setState(() => _pinMode = true)),
            const Spacer(),
            const Text('New to Opstation?', style: TextStyle(fontSize: 12.5, color: sec)),
            small('Sign up', _openSignup, bold: true),
            const SizedBox(width: 10),
            const Icon(Icons.lock_outline, size: 13, color: sec),
            const SizedBox(width: 4),
            const Text('Secured', style: TextStyle(fontSize: 12, color: sec)),
            small('Privacy policy', () => html.window.open('https://opstationerp.com/privacy', '_blank')),
          ]),
        ]),
      ),
    );
  }

  Widget _formPanel(bool isLoading, {required bool showLogo, LoginFormFrame frame = LoginFormFrame.card}) {
    if (_pinMode) return _pinPanel(isLoading, frame);
    if (frame == LoginFormFrame.bar) return _barPanel(isLoading);
    final sheet = frame == LoginFormFrame.sheet;
    // Solid white on a wide screen (mid-right card) and as a bottom sheet on a phone.
    const glass = false; // the card is solid white on every screen size
    final ink = glass ? Colors.white : _ink;
    final sec = glass ? const Color(0xC7FFFFFF) : AppTheme.textSecondary;
    final link = glass ? const Color(0xFF8FB4FF) : AppTheme.primary;
    final fill = glass ? const Color(0x1FFFFFFF) : const Color(0xFFFAFBFC);
    final edge = glass ? const Color(0x59FFFFFF) : null;
    return Container(
      decoration: BoxDecoration(
        color: glass ? const Color(0x730B1220) : Colors.white.withOpacity(0.97),
        borderRadius: sheet ? const BorderRadius.vertical(top: Radius.circular(24)) : BorderRadius.circular(20),
        border: glass ? Border.all(color: const Color(0x47FFFFFF)) : null,
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.4), blurRadius: 60, offset: const Offset(0, 24))],
      ),
      child: SingleChildScrollView(
        padding: sheet ? const EdgeInsets.fromLTRB(24, 28, 24, 24) : const EdgeInsets.fromLTRB(40, 36, 40, 32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: AutofillGroup(
            // Never "commit" on dispose: on the web that submits a hidden form,
            // which reloads the page. On a refresh the login screen mounts for
            // a split second while the session restores; the reload then cut
            // the session refresh short and signed the user out.
            onDisposeAction: AutofillContextAction.cancel,
            child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (showLogo) ...[
                Row(children: [
                  _HomeLink(child: Row(mainAxisSize: MainAxisSize.min, children: [
                    BrandLogo(size: 44),
                    SizedBox(width: 12),
                    Text('Opstation',
                        style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: ink)),
                  ])),
                ]),
                const SizedBox(height: 36),
              ],
              _diagnosticBanner(),
              Text('Welcome back',
                  style: TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.w800,
                      height: 1.1,
                      letterSpacing: -0.5,
                      color: ink)),
              const SizedBox(height: 8),
              Text('Sign in to your workspace',
                  style: TextStyle(color: sec, fontSize: 14)),
              const SizedBox(height: 36),
              Text('Email',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: ink)),
              const SizedBox(height: 6),
              TextField(
                controller: _emailCtrl,
                focusNode: _emailFocus,
                keyboardType: TextInputType.emailAddress,
                autofillHints: const [AutofillHints.email],
                textInputAction: TextInputAction.next,
                onSubmitted: (_) => _passFocus.requestFocus(),
                style: TextStyle(fontSize: 14, color: ink),
                decoration: InputDecoration(
                  hintText: 'name@company.com',
                  hintStyle: TextStyle(color: sec, fontSize: 14),
                  prefixIcon: Icon(Icons.email_outlined, size: 18, color: sec),
                  contentPadding: const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
                  filled: true,
                  fillColor: fill,
                  border: _border(edge),
                  enabledBorder: _border(edge),
                  focusedBorder: _border(AppTheme.primary).copyWith(
                      borderSide: const BorderSide(color: AppTheme.primary, width: 1.5)),
                ),
              ),
              const SizedBox(height: 18),
              Text('Password',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: ink)),
              const SizedBox(height: 6),
              TextField(
                controller: _passCtrl,
                focusNode: _passFocus,
                obscureText: _obscure,
                autofillHints: const [AutofillHints.password],
                onSubmitted: (_) => _submit(),
                style: TextStyle(fontSize: 14, color: ink),
                decoration: InputDecoration(
                  hintText: '••••••••',
                  hintStyle: TextStyle(color: sec, fontSize: 14),
                  prefixIcon: Icon(Icons.lock_outline, size: 18, color: sec),
                  suffixIcon: IconButton(
                    icon: Icon(
                        _obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                        size: 18,
                        color: sec),
                    onPressed: () => setState(() => _obscure = !_obscure),
                    tooltip: _obscure ? 'Show password' : 'Hide password',
                  ),
                  contentPadding: const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
                  filled: true,
                  fillColor: fill,
                  border: _border(edge),
                  enabledBorder: _border(edge),
                  focusedBorder: _border(AppTheme.primary).copyWith(
                      borderSide: const BorderSide(color: AppTheme.primary, width: 1.5)),
                ),
              ),
              const SizedBox(height: 18),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  InkWell(
                    onTap: () => _setRemember(!_rememberMe),
                    borderRadius: BorderRadius.circular(6),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        SizedBox(
                          width: 18,
                          height: 18,
                          child: Checkbox(
                            value: _rememberMe,
                            onChanged: (v) => _setRemember(v ?? true),
                            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            visualDensity: VisualDensity.compact,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                            side: BorderSide(color: sec, width: 1.5),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Text('Keep me signed in',
                            style: TextStyle(fontSize: 13, color: sec)),
                      ]),
                    ),
                  ),
                  TextButton(
                    onPressed: isLoading ? null : _forgotPassword,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: Text('Forgot password?',
                        style: TextStyle(fontSize: 13, color: link, fontWeight: FontWeight.w600)),
                  ),
                ],
              ),
              const SizedBox(height: 22),
              SizedBox(
                width: double.infinity,
                height: 50,
                child: ElevatedButton(
                  onPressed: isLoading ? null : _submit,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppTheme.primary,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    disabledBackgroundColor: AppTheme.primary.withOpacity(0.5),
                  ),
                  child: isLoading
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : const Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Text('Sign in',
                                style: TextStyle(
                                    fontSize: 15, fontWeight: FontWeight.w600, letterSpacing: 0.2)),
                            SizedBox(width: 8),
                            Icon(Icons.arrow_forward, size: 18),
                          ],
                        ),
                ),
              ),
              if (_pinReady)
                Center(
                  child: TextButton(
                    onPressed: isLoading ? null : () => setState(() => _pinMode = true),
                    child: Text('Sign in with PIN',
                        style: TextStyle(fontSize: 13, color: link, fontWeight: FontWeight.w600)),
                  ),
                ),
              const SizedBox(height: 18),
              Center(
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Text('New to Opstation?',
                      style: TextStyle(fontSize: 13, color: sec)),
                  TextButton(
                    onPressed: _openSignup,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: Text('Sign up',
                        style: TextStyle(fontSize: 13, color: link, fontWeight: FontWeight.w700)),
                  ),
                ]),
              ),
              const SizedBox(height: 14),
              Center(
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.lock_outline, size: 13, color: sec),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text('Secured & encrypted connection.',
                        style: TextStyle(fontSize: 11.5, color: sec),
                        textAlign: TextAlign.center),
                  ),
                ]),
              ),
              const SizedBox(height: 4),
              Center(
                child: TextButton(
                  style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact, padding: const EdgeInsets.symmetric(horizontal: 6)),
                  onPressed: () => html.window.open('https://opstationerp.com/privacy', '_blank'),
                  child: Text('Privacy policy',
                      style: TextStyle(fontSize: 11.5, color: sec,
                          decoration: TextDecoration.underline)),
                ),
              ),
            ],
          )),
        ),
      ),
    );
  }
}

/// One selectable organization row in the login-time picker. On hover it shows
/// a "running" (pulsing) green outline so the option under the cursor is clear.
class _OrgPickCard extends StatefulWidget {
  final String orgName;
  final String? role;
  final VoidCallback onTap;
  const _OrgPickCard({required this.orgName, this.role, required this.onTap});

  @override
  State<_OrgPickCard> createState() => _OrgPickCardState();
}

class _OrgPickCardState extends State<_OrgPickCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );
  bool _hover = false;

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  void _setHover(bool v) {
    if (v == _hover) return;
    setState(() => _hover = v);
    if (v) {
      _pulse.repeat(reverse: true);
    } else {
      _pulse.stop();
      _pulse.value = 0;
    }
  }

  @override
  Widget build(BuildContext context) {
    const green = AppTheme.success;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => _setHover(true),
      onExit: (_) => _setHover(false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedBuilder(
          animation: _pulse,
          builder: (_, __) {
            final t = _pulse.value; // 0..1 while hovering
            final borderColor = _hover
                ? Color.lerp(green.withOpacity(0.55), green, t)!
                : AppTheme.border;
            return Container(
              margin: const EdgeInsets.symmetric(vertical: 6),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
              decoration: BoxDecoration(
                color: _hover ? green.withOpacity(0.05) : Colors.white,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                    color: borderColor, width: _hover ? 2 : 1.2),
                boxShadow: _hover
                    ? [
                        BoxShadow(
                          color: green.withOpacity(0.18 + 0.22 * t),
                          blurRadius: 10 + 12 * t,
                          spreadRadius: 0.5 + 1.5 * t,
                        ),
                      ]
                    : null,
              ),
              child: Row(children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: (_hover ? green : AppTheme.primary).withOpacity(0.12),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  alignment: Alignment.center,
                  child: Icon(Icons.apartment_rounded,
                      size: 20, color: _hover ? green : AppTheme.primary),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(widget.orgName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 15, fontWeight: FontWeight.w700)),
                      if (widget.role != null && widget.role!.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(widget.role!,
                            style: const TextStyle(
                                fontSize: 11.5,
                                color: AppTheme.textSecondary)),
                      ],
                    ],
                  ),
                ),
                Icon(Icons.arrow_forward_ios_rounded,
                    size: 14,
                    color: _hover ? green : AppTheme.textSecondary.withOpacity(0.5)),
              ]),
            );
          },
        ),
      ),
    );
  }
}

/// The logo + name on the sign-in page: opens the Opstation website.
class _HomeLink extends StatelessWidget {
  final Widget child;
  const _HomeLink({required this.child});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: 'Go to opstationerp.com',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => html.window.location.assign('https://opstationerp.com'),
          child: child,
        ),
      ),
    );
  }
}
