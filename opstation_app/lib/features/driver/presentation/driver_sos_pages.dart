import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/database/app_database_provider.dart';
import '../../../core/services/device_gps_service.dart';
import '../../../core/services/sos_service.dart';
import '../../auth/providers/auth_controller.dart';
import '../services/vehicle_issue_service.dart';
import '../ui/driver_colors.dart';
import '../ui/driver_i18n.dart';

/// The red SOS pill for the headers.
class DriverSosButton extends StatelessWidget {
  const DriverSosButton({super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Material(
        color: DC.red,
        borderRadius: BorderRadius.circular(22),
        child: InkWell(
          borderRadius: BorderRadius.circular(22),
          onTap: () {
            // An alert sent in the last 60 seconds (and not marked safe): open it, do not send another.
            if (SosLast.recent) {
              Navigator.of(context).push(MaterialPageRoute<void>(
                  builder: (_) => DriverSosSentPage(
                        id: SosLast.id!,
                        lat: SosLast.lat,
                        lng: SosLast.lng,
                        accuracy: SosLast.accuracy,
                        vehicleId: SosLast.vehicleId,
                        vehicleReg: SosLast.vehicleReg,
                        resume: true,
                      )));
              return;
            }
            Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => const DriverSosHoldPage()));
          },
          child: const SizedBox(
            height: 44,
            width: 64,
            child: Center(
              child: Text('SOS',
                  style: TextStyle(
                      color: Colors.white,
                      fontSize: 20,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 1)),
            ),
          ),
        ),
      ),
    );
  }
}

/// The last alert this driver sent from this phone (kept in memory): a tap on SOS within 60 seconds
/// of it, while he has not marked himself safe, opens that alert and does not send a second one.
class SosLast {
  static String? id;
  static DateTime? at;
  static double? lat, lng, accuracy;
  static String? vehicleId, vehicleReg;
  static SosResult? res;
  static bool safe = false;

  static bool get recent =>
      id != null &&
      !safe &&
      at != null &&
      DateTime.now().difference(at!) < const Duration(seconds: 60);
}

/// One tap on SOS: a dark red page counts down from 5 by itself. No holding. The big white button
/// (or the back button) cancels: nothing is saved or sent. At zero the alert goes through the same
/// code as before ([SosService.raise], on the "sent" page). The phone vibrates every second, the
/// screen stays on and the location is looked for from the first moment.
class DriverSosHoldPage extends ConsumerStatefulWidget {
  const DriverSosHoldPage({super.key});

  @override
  ConsumerState<DriverSosHoldPage> createState() => _DriverSosHoldPageState();
}

class _DriverSosHoldPageState extends ConsumerState<DriverSosHoldPage>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  static const _seconds = 5;
  static const _bg = Color(0xFF991B1B);
  late final AnimationController _ring =
      AnimationController(vsync: this, duration: const Duration(seconds: _seconds))
        ..forward();
  late final DateTime _deadline =
      DateTime.now().add(const Duration(seconds: _seconds));
  Timer? _tick;
  int _left = _seconds;
  bool _fired = false;
  bool _cancelled = false;
  Future<DeviceFix?>? _fixF;
  Future<Map<String, dynamic>?>? _vehF;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    try {
      WakelockPlus.enable();
    } catch (_) {}
    HapticFeedback.heavyImpact();
    _startLocating();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => _onTick());
  }

  /// Looking for the location starts at the tap, so sending does not wait at zero.
  void _startLocating() {
    final gps = ref.read(deviceGpsServiceProvider);
    _fixF = () async {
      try {
        var f = await gps.getQuickFix(maxAge: const Duration(minutes: 30));
        f ??= await gps.getFix(timeout: const Duration(seconds: 6));
        return f;
      } catch (_) {
        return null;
      }
    }();
    final user = ref.read(authControllerProvider).valueOrNull;
    final db = ref.read(appDatabaseProvider);
    if (user != null && (user.organizationId ?? '').isNotEmpty) {
      _vehF = VehicleIssues.myVehicle(db, user.organizationId!, user.id)
          .then<Map<String, dynamic>?>((v) => v)
          .catchError((_) => null);
    }
  }

  void _onTick() {
    if (_fired || _cancelled || !mounted) return;
    final left = _deadline.difference(DateTime.now()).inSeconds + 1;
    final shown = left.clamp(0, _seconds);
    if (shown != _left) {
      setState(() => _left = shown);
      HapticFeedback.heavyImpact(); // the phone vibrates every second
    }
    if (!DateTime.now().isBefore(_deadline)) _fire();
  }

  /// The app was in the background during the count: the alert still goes at zero, or now.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        !_fired &&
        !_cancelled &&
        !DateTime.now().isBefore(_deadline)) {
      _fire();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _tick?.cancel();
    _ring.dispose();
    try {
      WakelockPlus.disable();
    } catch (_) {}
    super.dispose();
  }

  void _cancel() {
    if (_fired || _cancelled) return;
    _cancelled = true;
    _tick?.cancel();
    final messenger = ScaffoldMessenger.of(context);
    Navigator.of(context).pop();
    messenger.showSnackBar(SnackBar(
        content: Text('${urWord('soscancelled')} / ${enWord('soscancelled')}')));
  }

  Future<void> _fire() async {
    if (_fired || _cancelled) return;
    _fired = true;
    _tick?.cancel();
    final nav = Navigator.of(context);
    final id = SosService.newId();
    DeviceFix? fix;
    Map<String, dynamic>? veh;
    try {
      fix = await _fixF?.timeout(const Duration(seconds: 3), onTimeout: () => null);
    } catch (_) {}
    try {
      veh = await _vehF?.timeout(const Duration(seconds: 2), onTimeout: () => null);
    } catch (_) {}
    if (!mounted) return;
    nav.pushReplacement(MaterialPageRoute<void>(
      builder: (_) => DriverSosSentPage(
        id: id,
        lat: fix?.lat,
        lng: fix?.lng,
        accuracy: fix?.accuracy,
        vehicleId: veh?['id'] as String?,
        vehicleReg: veh?['reg_no'] as String?,
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    return DriverScope(
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _cancel(); // the phone's back button cancels
        },
        child: Scaffold(
          backgroundColor: _bg,
          body: SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
              child: Column(
                children: [
                  const Spacer(),
                  Bi.w('sossending',
                      color: Colors.white,
                      urSize: 26,
                      enSize: 15,
                      align: TextAlign.center),
                  const SizedBox(height: 28),
                  AnimatedBuilder(
                    animation: _ring,
                    builder: (_, __) => SizedBox(
                      width: 220,
                      height: 220,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          SizedBox(
                            width: 220,
                            height: 220,
                            child: CircularProgressIndicator(
                              value: 1 - _ring.value, // the ring empties
                              strokeWidth: 14,
                              backgroundColor: Colors.white24,
                              color: Colors.white,
                            ),
                          ),
                          LtrText('$_left',
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 110,
                                  fontWeight: FontWeight.w900,
                                  height: 1.1)),
                        ],
                      ),
                    ),
                  ),
                  const Spacer(),
                  Bi.w('sosmistake',
                      color: Colors.white,
                      urSize: 20,
                      enSize: 12,
                      align: TextAlign.center),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    height: 56,
                    child: ElevatedButton(
                      onPressed: _cancel,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.white,
                        foregroundColor: _bg,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(18)),
                      ),
                      child: Bi.w('soscancel',
                          color: _bg,
                          urSize: 26,
                          enSize: 15,
                          align: TextAlign.center),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// After the hold: sends the alert and shows who was told. With no signal the alert waits and goes
/// as soon as there is signal; meanwhile the driver can open an SMS / WhatsApp message himself.
class DriverSosSentPage extends ConsumerStatefulWidget {
  final String id;
  final double? lat;
  final double? lng;
  final double? accuracy;
  final String? vehicleId;
  final String? vehicleReg;

  /// Opened again for an alert that was already sent: show it, do not send it a second time.
  final bool resume;
  const DriverSosSentPage({
    super.key,
    this.resume = false,
    required this.id,
    this.lat,
    this.lng,
    this.accuracy,
    this.vehicleId,
    this.vehicleReg,
  });

  @override
  ConsumerState<DriverSosSentPage> createState() => _DriverSosSentPageState();
}

class _DriverSosSentPageState extends ConsumerState<DriverSosSentPage> {
  SosResult? _res;
  bool _waiting = false;
  bool _safeSent = false;
  List<SosContact> _contacts = [];
  Timer? _retry;

  @override
  void initState() {
    super.initState();
    if (!widget.resume) {
      SosLast.id = widget.id;
      SosLast.at = DateTime.now();
      SosLast.lat = widget.lat;
      SosLast.lng = widget.lng;
      SosLast.accuracy = widget.accuracy;
      SosLast.vehicleId = widget.vehicleId;
      SosLast.vehicleReg = widget.vehicleReg;
      SosLast.res = null;
      SosLast.safe = false;
    }
    _go();
  }

  @override
  void dispose() {
    _retry?.cancel();
    super.dispose();
  }

  Future<void> _go() async {
    final db = ref.read(appDatabaseProvider);
    _contacts = await SosService.contacts(db);
    if (mounted) setState(() {});
    if (widget.resume) {
      final last = SosLast.res;
      if (mounted) setState(() { _res = last; _waiting = last == null; });
      if (last == null) _startRetry(db);
      return;
    }
    final r = await SosService.raise(
      db,
      id: widget.id,
      vehicleId: widget.vehicleId,
      vehicleReg: widget.vehicleReg,
      lat: widget.lat,
      lng: widget.lng,
      accuracy: widget.accuracy,
    );
    SosLast.res = r;
    if (!mounted) return;
    setState(() {
      _res = r;
      _waiting = r == null;
    });
    if (r == null) _startRetry(db);
  }

  void _startRetry(dynamic db) {
    // No signal: try again every 20 seconds while this page is open.
    _retry = Timer.periodic(const Duration(seconds: 20), (t) async {
      final out = await SosService.flush(db);
      if (out.containsKey(widget.id) && mounted) {
        t.cancel();
        SosLast.res = out[widget.id];
        setState(() {
          _res = out[widget.id];
          _waiting = false;
        });
      }
    });
  }

  String get _text {
    final map = widget.lat != null
        ? ' https://maps.google.com/?q=${widget.lat},${widget.lng}'
        : '';
    final veh =
        (widget.vehicleReg ?? '').isNotEmpty ? ' (${widget.vehicleReg})' : '';
    final name = ref.read(authControllerProvider).valueOrNull?.name ?? '';
    return 'SOS! $name$veh needs help.$map';
  }

  String _digits(String p) {
    var d = p.replaceAll(RegExp(r'[^0-9]'), '');
    if (d.startsWith('00')) d = d.substring(2);
    if (d.startsWith('0')) d = '92${d.substring(1)}';
    return d;
  }

  Future<void> _openSms(SosContact c) async {
    await launchUrl(
        Uri(scheme: 'sms', path: c.phone, queryParameters: {'body': _text}));
  }

  Future<void> _openWa(SosContact c) async {
    await launchUrl(
        Uri.parse(
            'https://wa.me/${_digits(c.phone)}?text=${Uri.encodeComponent(_text)}'),
        mode: LaunchMode.externalApplication);
  }

  Future<void> _safe() async {
    final ok = await SosService.allClear(widget.id);
    if (ok) SosLast.safe = true;
    if (mounted) {
      setState(() => _safeSent = ok);
      if (ok) Navigator.of(context).pop();
    }
  }

  (String, Color) _label(String s) => switch (s) {
        'sent' => ('sent', DC.green),
        'partial' => ('sent', DC.green),
        'not_configured' => ('notset', DC.mute),
        'none' => ('notset', DC.mute),
        _ => ('failed', DC.red),
      };

  Widget _row(IconData icon, String name, String? status) {
    final waiting = status == null;
    final (k, c) = waiting ? ('waiting', DC.mute) : _label(status);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
          color: DC.card, borderRadius: BorderRadius.circular(14)),
      child: Row(
        children: [
          Icon(icon, color: DC.ink, size: 26),
          const SizedBox(width: 12),
          Expanded(
              child: Text(name,
                  style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                      color: DC.ink))),
          Bi.w(k, color: c, urSize: 17, enSize: 11),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    final noContacts = _contacts.isEmpty &&
        _res != null &&
        _res!.sms == 'none' &&
        _res!.wa == 'none' &&
        _res!.email == 'none';
    return DriverScope(
      child: DriverDir(child: Scaffold(
          backgroundColor: DC.red,
          body: SafeArea(
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
                const SizedBox(height: 8),
                Center(
                  child: Container(
                    width: 64,
                    height: 64,
                    decoration: const BoxDecoration(
                        color: Colors.white, shape: BoxShape.circle),
                    child: Icon(_waiting ? Icons.schedule : Icons.check,
                        size: 44, color: DC.red),
                  ),
                ),
                const SizedBox(height: 10),
                Bi.w(_waiting ? 'sosqueued' : 'sossent',
                    color: Colors.white,
                    urSize: 26,
                    enSize: 14,
                    align: TextAlign.center),
                const SizedBox(height: 18),
                Bi.w('whotold', color: Colors.white, urSize: 18, enSize: 11),
                const SizedBox(height: 8),
                _row(Icons.sms_outlined, 'SMS', _waiting ? null : _res?.sms),
                _row(Icons.chat_outlined, 'WhatsApp',
                    _waiting ? null : _res?.wa),
                _row(
                    Icons.mail_outline, 'Email', _waiting ? null : _res?.email),
                if (noContacts)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Bi.w('nocontacts',
                        color: Colors.white,
                        urSize: 16,
                        enSize: 11,
                        align: TextAlign.center),
                  ),
                const SizedBox(height: 6),
                Center(
                  child: Bi.w(widget.lat != null ? 'locshared' : 'locnone',
                      color: Colors.white, urSize: 16, enSize: 11, bold: false),
                ),
                if (widget.lat != null) ...[
                  const SizedBox(height: 8),
                  SizedBox(
                    height: 48,
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        await Clipboard.setData(ClipboardData(
                            text:
                                'https://www.google.com/maps?q=${widget.lat},${widget.lng}'));
                        if (!context.mounted) return;
                        ScaffoldMessenger.of(context)
                          ..hideCurrentSnackBar()
                          ..showSnackBar(SnackBar(
                              content: Text(dt(ref, 'لنک کاپی ہو گیا',
                                  'Location link copied'))));
                      },
                      icon: const Icon(Icons.copy, size: 22),
                      label: Bi.w('copyloc',
                          color: Colors.white,
                          urSize: 17,
                          enSize: 11,
                          align: TextAlign.center),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        side: const BorderSide(color: Colors.white, width: 2),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14)),
                      ),
                    ),
                  ),
                ],
                if (_waiting && _contacts.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  for (final c
                      in _contacts.where((c) => c.phone.isNotEmpty).take(3))
                    Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(14)),
                      child: Row(
                        children: [
                          Expanded(
                              child: Text(c.name,
                                  style: TextStyle(
                                      fontSize: 17,
                                      fontWeight: FontWeight.w800,
                                      color: DC.dk))),
                          IconButton(
                              onPressed: () => _openSms(c),
                              icon: const Icon(Icons.sms, color: DC.blue),
                              tooltip: 'SMS'),
                          IconButton(
                              onPressed: () => _openWa(c),
                              icon: const Icon(Icons.chat, color: DC.green),
                              tooltip: 'WhatsApp'),
                        ],
                      ),
                    ),
                ],
                const SizedBox(height: 16),
                SizedBox(
                  height: 56,
                  child: ElevatedButton.icon(
                    onPressed: () =>
                        launchUrl(Uri(scheme: 'tel', path: '1122')),
                    icon: const Icon(Icons.call, size: 28),
                    label: Bi.w('call1122',
                        color: DC.dk,
                        urSize: 22,
                        enSize: 13,
                        align: TextAlign.center),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.white,
                      foregroundColor: DC.dk,
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(18)),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  height: 56,
                  child: OutlinedButton(
                    onPressed: _safeSent ? null : _safe,
                    style: OutlinedButton.styleFrom(
                      side: const BorderSide(color: Colors.white, width: 2),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(18)),
                    ),
                    child: Bi.w('imsafe',
                        color: Colors.white,
                        urSize: 22,
                        enSize: 13,
                        align: TextAlign.center),
                  ),
                ),
                const SizedBox(height: 6),
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Bi.w('ok',
                      color: Colors.white,
                      urSize: 18,
                      enSize: 11,
                      align: TextAlign.center),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
