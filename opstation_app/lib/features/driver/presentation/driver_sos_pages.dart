import 'dart:async';

import 'package:flutter/material.dart';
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
          onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => const DriverSosHoldPage())),
          child: const SizedBox(
            height: 44,
            width: 78,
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

/// Hold the red button for 3 seconds to send the distress message. Letting go cancels.
class DriverSosHoldPage extends ConsumerStatefulWidget {
  const DriverSosHoldPage({super.key});

  @override
  ConsumerState<DriverSosHoldPage> createState() => _DriverSosHoldPageState();
}

class _DriverSosHoldPageState extends ConsumerState<DriverSosHoldPage>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctl =
      AnimationController(vsync: this, duration: const Duration(seconds: 3))
        ..addStatusListener((s) {
          if (s == AnimationStatus.completed) _fire();
        });
  bool _fired = false;

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  Future<void> _fire() async {
    if (_fired) return;
    _fired = true;
    final nav = Navigator.of(context);
    final user = ref.read(authControllerProvider).valueOrNull;
    final db = ref.read(appDatabaseProvider);
    final id = SosService.newId();
    // Location: the phone's last position is enough (a live fix could take long when help is needed).
    var fix = await ref
        .read(deviceGpsServiceProvider)
        .getQuickFix(maxAge: const Duration(minutes: 30));
    fix ??= await ref
        .read(deviceGpsServiceProvider)
        .getFix(timeout: const Duration(seconds: 6));
    Map<String, dynamic>? veh;
    if (user != null && (user.organizationId ?? '').isNotEmpty) {
      veh = await VehicleIssues.myVehicle(db, user.organizationId!, user.id);
    }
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
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Scaffold(
          backgroundColor: DC.bg,
          appBar: AppBar(
            backgroundColor: DC.card,
            foregroundColor: DC.ink,
            surfaceTintColor: DC.card,
            leading: const BackButton(),
            title: Bi.w('sos', color: DC.ink, urSize: 22, enSize: 12),
          ),
          body: SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                children: [
                  const Spacer(),
                  Bi.w('sosholdt',
                      color: DC.ink,
                      urSize: 22,
                      enSize: 13,
                      align: TextAlign.center),
                  const SizedBox(height: 28),
                  GestureDetector(
                    onTapDown: (_) => _ctl.forward(),
                    onTapUp: (_) {
                      if (!_fired) _ctl.reset();
                    },
                    onTapCancel: () {
                      if (!_fired) _ctl.reset();
                    },
                    child: AnimatedBuilder(
                      animation: _ctl,
                      builder: (_, __) => SizedBox(
                        width: 230,
                        height: 230,
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            SizedBox(
                              width: 230,
                              height: 230,
                              child: CircularProgressIndicator(
                                value: _ctl.value,
                                strokeWidth: 12,
                                backgroundColor: DC.line,
                                color: DC.red,
                              ),
                            ),
                            Container(
                              width: 180,
                              height: 180,
                              decoration: const BoxDecoration(
                                  color: DC.red, shape: BoxShape.circle),
                              child: const Center(
                                child: Text('SOS',
                                    style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 52,
                                        fontWeight: FontWeight.w900)),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 28),
                  Bi.w('sosgoes',
                      color: DC.mute,
                      urSize: 16,
                      enSize: 11,
                      bold: false,
                      align: TextAlign.center),
                  const Spacer(),
                  SizedBox(
                    width: double.infinity,
                    height: 62,
                    child: OutlinedButton(
                      onPressed: () => Navigator.of(context).pop(),
                      style: OutlinedButton.styleFrom(
                        side: BorderSide(color: DC.line, width: 2),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(18)),
                      ),
                      child: Bi.w('cancel',
                          color: DC.ink,
                          urSize: 22,
                          enSize: 13,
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
  const DriverSosSentPage({
    super.key,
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
    final r = await SosService.raise(
      db,
      id: widget.id,
      vehicleId: widget.vehicleId,
      vehicleReg: widget.vehicleReg,
      lat: widget.lat,
      lng: widget.lng,
      accuracy: widget.accuracy,
    );
    if (!mounted) return;
    setState(() {
      _res = r;
      _waiting = r == null;
    });
    if (r == null) {
      // No signal: try again every 20 seconds while this page is open.
      _retry = Timer.periodic(const Duration(seconds: 20), (t) async {
        final out = await SosService.flush(db);
        if (out.containsKey(widget.id) && mounted) {
          t.cancel();
          setState(() {
            _res = out[widget.id];
            _waiting = false;
          });
        }
      });
    }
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
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Scaffold(
          backgroundColor: DC.red,
          body: SafeArea(
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
                const SizedBox(height: 8),
                Center(
                  child: Container(
                    width: 76,
                    height: 76,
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
                  height: 66,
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
                  height: 66,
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
