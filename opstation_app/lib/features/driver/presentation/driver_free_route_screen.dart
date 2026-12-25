import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart' show DateFormat;

import '../../../core/services/device_gps_service.dart';
import '../../../core/services/sound_controller.dart';
import '../../../shared/widgets/slide_to_confirm.dart';
import '../../audit/data/audit_repository.dart';
import '../../auth/providers/auth_controller.dart';
import '../../dispatch/data/delivery_repository.dart';
import '../../auth/models/user_role.dart';
import '../../dispatch/models/delivery.dart';
import '../../reports/services/nominatim_client.dart';
import '../../salesperson/services/free_visit_photo_service.dart';
import '../../uploads/data/upload_queue_repository.dart';
import '../../../core/database/app_database_provider.dart';
import '../services/dua_safar.dart';
import '../services/route_vehicle.dart';
import '../services/vehicle_scan_service.dart';
import '../ui/driver_colors.dart';
import '../ui/driver_i18n.dart';
import 'vehicle_scan_flow.dart';

/// A driver's free route: he marks the places he goes to as he goes — each with a picture taken
/// there, stamped with the coordinates — and ends the route when he is done. It is a job of his own
/// (job type "free"), so its report is the driver's Delivery Report with the start, the visits, the
/// distance of every leg and the way back.
class DriverFreeRouteScreen extends ConsumerStatefulWidget {
  const DriverFreeRouteScreen({super.key, required this.deliveryId});

  final String deliveryId;

  @override
  ConsumerState<DriverFreeRouteScreen> createState() =>
      _DriverFreeRouteScreenState();
}

class _DriverFreeRouteScreenState extends ConsumerState<DriverFreeRouteScreen> {
  Delivery? _d;
  bool _loading = true;
  String?
      _loadError; // the route could not be read: a message and Retry instead of an endless spinner
  String _step = ''; // what Mark visit is doing now
  bool _marking = false;
  bool _ending = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    Delivery? d;
    try {
      d = await ref
          .read(deliveryRepositoryProvider)
          .byId(widget.deliveryId)
          .timeout(const Duration(seconds: 15));
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        if (_d == null)
          _loadError = dt(ref, 'یہ روٹ کھل نہیں سکا۔ دوبارہ کوشش کریں',
              'This route could not be opened. Please try again.');
      });
      return;
    }
    if (!mounted) return;
    setState(() {
      _d = d;
      _loading = false;
      _loadError = null;
    });
    // Already ended (e.g. opened again from the list): show its report screen instead.
    if (d != null && d.status != DeliveryStatus.inProgress) {
      context.pushReplacement('/driver/delivery/${d.id}');
    }
  }

  void _say(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  void _quietly(Future<void> f) {
    f.catchError((_) {});
  }

  /// Mark visit: the phone's GPS point, with the picture taken there.
  Future<void> _markVisit() async {
    final d = _d;
    if (_marking || d == null) return;
    setState(() {
      _marking = true;
      _step = dt(ref, 'لوکیشن لے رہے ہیں...', 'Getting your location...');
    });
    try {
      final gate = await ref.read(deviceGpsServiceProvider).getFixMandatory();
      if (!mounted) return;
      switch (gate.outcome) {
        case GpsOutcome.serviceDisabled:
          _say(dt(ref, 'فون کی لوکیشن (GPS) آن کریں، پھر دوبارہ کوشش کریں',
              'Turn on your device location (GPS) to mark a visit, then try again.'));
          return;
        case GpsOutcome.permissionBlocked:
          _say(dt(ref, 'لوکیشن کی اجازت بند ہے۔ فون کی سیٹنگز میں Opstation کے لیے کھولیں',
              'Location permission is blocked. Enable it for Opstation in your phone Settings, then try again.'));
          return;
        case GpsOutcome.permissionDenied:
          _say(dt(ref, 'وزٹ لگانے کے لیے لوکیشن کی اجازت چاہیے۔ اجازت دیں اور دوبارہ کوشش کریں',
              'Location permission is required to mark a visit. Please allow it and try again.'));
          return;
        default:
          break;
      }
      final fix = gate.fix;
      if (fix == null) {
        _say(dt(ref, 'GPS جواب نہیں دے رہا، وزٹ محفوظ نہیں ہوا۔ کھلی جگہ پر جائیں اور دوبارہ کوشش کریں',
            'GPS is not responding, so the visit was not saved. Step outside or near a window for a few seconds, then try again.'));
        return;
      }
      // The camera opens first. Closing it without a picture marks nothing; a camera that cannot be
      // opened still marks the visit (without a picture).
      setState(() => _step = dt(ref, 'کیمرہ کھل رہا ہے...', 'Opening the camera...'));
      final shot = await ref
          .read(freeVisitPhotoServiceProvider)
          .shoot(lat: fix.lat, lng: fix.lng);
      if (!mounted) return;
      if (shot.result == FreeVisitShotResult.cancelled) {
        _say(dt(ref, 'وزٹ نہیں لگا۔ وزٹ لگانے کے لیے فوٹو لیں',
            'Visit not marked. Take the picture to mark the visit.'));
        return;
      }
      setState(() => _step = dt(ref, 'وزٹ محفوظ ہو رہا ہے...', 'Saving the visit...'));
      final repo = ref.read(deliveryRepositoryProvider);
      final user = ref.read(authControllerProvider).valueOrNull;
      final stopNumber = d.stops.length + 1;
      String? remote;
      if (shot.path != null) {
        remote = freeRoutePhotoRemotePath(
            deliveryId: d.id,
            driverName: user?.name ?? d.driverName ?? 'driver',
            stopNumber: stopNumber,
            at: DateTime.now());
        try {
          // Queued first: the visit only points at the picture once it is queued.
          await ref.read(uploadQueueRepositoryProvider).enqueue(
                localPath: shot.path!,
                remotePath: remote,
                bucket: 'opstation-photos',
                entityType: 'delivery_stop',
                entityId: '${d.id}#visit$stopNumber',
              );
        } catch (_) {
          remote = null;
        }
      }
      final stop = await repo
          .addFreeVisit(
            deliveryId: d.id,
            lat: fix.lat,
            lng: fix.lng,
            accuracy: fix.accuracy,
            photoRemotePath: remote,
          )
          .timeout(const Duration(seconds: 20),
              onTimeout: () => throw StateError(
                  'The phone took too long to save the visit. Please try again.'));
      ref.read(soundControllerProvider.notifier).play(AppSound.visitMarked);
      _say(shot.path == null
          ? dt(ref, 'وزٹ $stopNumber لگ گیا (کیمرہ نہیں کھلا، فوٹو نہیں ہے)',
              'Visit $stopNumber marked (the camera could not be opened, so no picture)')
          : dt(ref, 'وزٹ $stopNumber فوٹو کے ساتھ لگ گیا \u2713',
              'Visit $stopNumber marked with a photo \u2713'));
      await _reload();
      // The place name, without keeping the driver waiting.
      final nomi = ref.read(nominatimClientProvider);
      _quietly(() async {
        final name = await nomi.reverseGeocode(fix.lat, fix.lng);
        if (name != null && name.trim().isNotEmpty) {
          await repo.renameStop(stop.id, name);
          if (mounted) await _reload();
        }
      }());
    } catch (e) {
      _say('${dt(ref, 'وزٹ نہیں لگ سکا', 'Could not mark the visit')}: ${'$e'.replaceFirst('Bad state: ', '')}');
    } finally {
      if (mounted) setState(() => _marking = false);
    }
  }

  /// Slide to end: the point the driver is at is the return location.
  Future<void> _end() async {
    final d = _d;
    if (d == null || _ending) return;
    if (d.stops.isEmpty) {
      final ok = await Navigator.of(context).push<bool>(
          MaterialPageRoute<bool>(builder: (_) => const _EndNoVisitsPage()));
      if (ok != true) return;
    }
    setState(() => _ending = true);
    try {
      final repo = ref.read(deliveryRepositoryProvider);
      final gps = ref.read(deviceGpsServiceProvider);
      final quick =
          await gps.getQuickFix(); // the return location, without waiting
      await repo.endDelivery(
          deliveryId: d.id,
          lat: quick?.lat,
          lng: quick?.lng,
          accuracy: quick?.accuracy);
      _quietly(ref
          .read(auditLoggerProvider)
          .deliveryCompleted(deliveryId: d.id, early: false));
      ref.read(soundControllerProvider.notifier).play(AppSound.routeEnd);
      if (quick == null) {
        _quietly(() async {
          final fix = await gps.getFix(timeout: const Duration(seconds: 20));
          if (fix != null)
            await repo.recordEnd(d.id,
                lat: fix.lat, lng: fix.lng, accuracy: fix.accuracy);
        }());
      }
      if (!mounted) return;
      context.pushReplacement(
          '/driver/delivery/${d.id}'); // the finished route, with its report
    } catch (e) {
      _say('$e'.replaceFirst('Bad state: ', ''));
    } finally {
      if (mounted) setState(() => _ending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    ref.watch(driverLangProvider);
    final d = _d;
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
            title: Bi.w('freeroute', color: DC.ink, urSize: 22, enSize: 12),
          ),
          body: _loading
              ? const Center(child: CircularProgressIndicator())
              : d == null
                  ? Center(
                      child: _loadError == null
                          ? Bi.w('nojob',
                              color: DC.ink, urSize: 20, enSize: 12)
                          : Padding(
                              padding: const EdgeInsets.all(24),
                              child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(_loadError!,
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                            fontSize: 16, color: DC.ink)),
                                    const SizedBox(height: 12),
                                    SizedBox(
                                      height: 48,
                                      child: OutlinedButton.icon(
                                        onPressed: () {
                                          setState(() {
                                            _loading = true;
                                            _loadError = null;
                                          });
                                          _reload();
                                        },
                                        icon: const Icon(Icons.refresh),
                                        label: Text(dt(ref, 'دوبارہ', 'Try again')),
                                      ),
                                    ),
                                  ]),
                            ),
                    )
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
                      children: [
                        Container(
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                              color: DC.blue,
                              borderRadius: BorderRadius.circular(18)),
                          child: Row(children: [
                            const Icon(Icons.add_road,
                                size: 30, color: Colors.white),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(children: [
                                      const Icon(Icons.place,
                                          size: 22, color: Colors.white),
                                      const SizedBox(width: 6),
                                      LtrText('${d.stops.length}',
                                          style: const TextStyle(
                                              fontSize: 26,
                                              fontWeight: FontWeight.w900,
                                              color: Colors.white)),
                                      const SizedBox(width: 8),
                                      Flexible(
                                          child: Bi.w('visitsn',
                                              color: Colors.white,
                                              urSize: 17,
                                              enSize: 11)),
                                    ]),
                                    if (d.startedAt != null)
                                      Row(children: [
                                        const Icon(Icons.schedule,
                                            size: 16, color: Colors.white70),
                                        const SizedBox(width: 6),
                                        LtrText(
                                            DateFormat('hh:mm a')
                                                .format(d.startedAt!),
                                            style: const TextStyle(
                                                fontSize: 14,
                                                color: Colors.white70,
                                                fontWeight: FontWeight.w700)),
                                      ]),
                                  ]),
                            ),
                          ]),
                        ),
                        const SizedBox(height: 14),
                        if (d.stops.isEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 24),
                            child: Bi.w('freehint',
                                color: DC.mute,
                                urSize: 18,
                                enSize: 12,
                                bold: false,
                                align: TextAlign.center),
                          )
                        else
                          for (final s in d.stops)
                            Container(
                              margin: const EdgeInsets.only(bottom: 8),
                              constraints: const BoxConstraints(minHeight: 56),
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 12, vertical: 6),
                              decoration: BoxDecoration(
                                  color: DC.green.withOpacity(0.14),
                                  border: Border.all(
                                      color: DC.green.withOpacity(0.5)),
                                  borderRadius: BorderRadius.circular(14)),
                              child: Row(children: [
                                Container(
                                  width: 32,
                                  height: 32,
                                  alignment: Alignment.center,
                                  decoration: const BoxDecoration(
                                      color: DC.green, shape: BoxShape.circle),
                                  child: LtrText('${s.sequence + 1}',
                                      style: const TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.w800,
                                          fontSize: 15)),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      children: [
                                        Ltr(
                                          child: Text(s.customerName,
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                  fontSize: 16,
                                                  fontWeight: FontWeight.w700,
                                                  color: DC.ink)),
                                        ),
                                        if (s.deliveredAt != null)
                                          LtrText(
                                              DateFormat('hh:mm a')
                                                  .format(s.deliveredAt!),
                                              style: TextStyle(
                                                  fontSize: 13,
                                                  color: DC.mute,
                                                  fontWeight: FontWeight.w600)),
                                      ]),
                                ),
                                if (s.photoPaths.isNotEmpty)
                                  const Icon(Icons.photo_camera_outlined,
                                      size: 22, color: DC.green),
                              ]),
                            ),
                      ],
                    ),
          bottomNavigationBar:
              (d == null || d.status != DeliveryStatus.inProgress)
                  ? null
                  : Material(
                      color: DC.card,
                      elevation: 10,
                      child: SafeArea(
                        top: false,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                          child: Column(mainAxisSize: MainAxisSize.min, children: [
                            SizedBox(
                              width: double.infinity,
                              height: 56,
                              child: ElevatedButton(
                                onPressed: _marking ? null : _markVisit,
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: DC.black,
                                  foregroundColor: Colors.white,
                                  shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(16)),
                                ),
                                child: _marking
                                    ? Row(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: [
                                          const SizedBox(
                                              width: 20,
                                              height: 20,
                                              child: CircularProgressIndicator(
                                                  strokeWidth: 2.5,
                                                  color: Colors.white)),
                                          const SizedBox(width: 10),
                                          Flexible(
                                              child: Text(_step,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: const TextStyle(
                                                      fontSize: 15,
                                                      fontWeight:
                                                          FontWeight.w700))),
                                        ],
                                      )
                                    : Row(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: [
                                          const Icon(Icons.photo_camera,
                                              size: 26, color: Colors.white),
                                          const SizedBox(width: 10),
                                          Flexible(
                                              child: Bi.w('markvisit',
                                                  color: Colors.white,
                                                  urSize: 20,
                                                  enSize: 12,
                                                  align: TextAlign.center)),
                                        ],
                                      ),
                              ),
                            ),
                            const SizedBox(height: 8),
                            SlideToConfirm(
                              rtl: driverTextDirection(
                                      ref.read(driverLangProvider)) ==
                                  TextDirection.rtl,
                              key: const ValueKey('slide-end-free'),
                              label: _ending
                                  ? 'Ending...'
                                  : 'Slide to end free route',
                              labelWidget: Bi.w('endfree',
                                  color: Colors.white,
                                  urSize: 19,
                                  enSize: 11,
                                  align: TextAlign.center),
                              icon: Icons.flag_outlined,
                              color: DC.green,
                              onConfirmed: _end,
                              disabled: _ending || _marking,
                            ),
                          ]),
                        ),
                      ),
                    ),
        ),
      ),
    );
  }
}

/// "End with no visits?": two large buttons (pops true to end, false to keep going).
class _EndNoVisitsPage extends ConsumerWidget {
  const _EndNoVisitsPage();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    DC.sync(context);
    return DriverScope(
      child: DriverDir(
        child: Scaffold(
          backgroundColor: DC.bg,
          body: SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(children: [
                const Spacer(),
                Icon(Icons.add_road, size: 96, color: DC.mute),
                const SizedBox(height: 16),
                Bi.w('novisits',
                    color: DC.ink,
                    urSize: 24,
                    enSize: 14,
                    maxLines: 3,
                    align: TextAlign.center),
                const Spacer(),
                SizedBox(
                  width: double.infinity,
                  height: 60,
                  child: ElevatedButton(
                    onPressed: () => Navigator.of(context).pop(true),
                    style: ElevatedButton.styleFrom(
                        backgroundColor: DC.red,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(18))),
                    child: Bi.w('yesend',
                        color: Colors.white,
                        urSize: 22,
                        enSize: 13,
                        align: TextAlign.center),
                  ),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  height: 60,
                  child: ElevatedButton(
                    onPressed: () => Navigator.of(context).pop(false),
                    style: ElevatedButton.styleFrom(
                        backgroundColor: DC.green,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(18))),
                    child: Bi.w('nokeep',
                        color: Colors.white,
                        urSize: 22,
                        enSize: 13,
                        align: TextAlign.center),
                  ),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

/// Tapping "Free route" opens this page and starts nothing: the blue slider does. It runs the same
/// steps as before (vehicle QR scan when the company asks for it, GPS fix, start sound or dua), then
/// opens the running free route.
class DriverFreeRouteStartPage extends ConsumerStatefulWidget {
  const DriverFreeRouteStartPage({super.key});

  @override
  ConsumerState<DriverFreeRouteStartPage> createState() =>
      _DriverFreeRouteStartPageState();
}

class _DriverFreeRouteStartPageState
    extends ConsumerState<DriverFreeRouteStartPage> {
  bool _starting = false;

  Future<void> _start() async {
    if (_starting) return;
    final messenger = ScaffoldMessenger.of(context);
    void say(String m) => messenger.showSnackBar(SnackBar(content: Text(m)));
    final me = ref.read(authControllerProvider).valueOrNull;
    final db = ref.read(appDatabaseProvider);
    String? scannedReg;
    if (me != null && await VehicleScan.required(db, me.organizationId)) {
      if (!mounted) return;
      final v = await scanVehicleForStart(context, ref);
      if (v == null || !mounted) return;
      scannedReg = '${v['reg_no'] ?? ''}';
    }
    setState(() => _starting = true);
    try {
      final user = ref.read(authControllerProvider).valueOrNull;
      if (user == null) throw StateError('Please sign in again.');
      DeviceFix? fix;
      try {
        fix = await ref
            .read(deviceGpsServiceProvider)
            .getFix(timeout: const Duration(seconds: 5))
            .timeout(const Duration(seconds: 7), onTimeout: () => null);
      } catch (_) {}
      final d = await ref.read(deliveryRepositoryProvider).startFreeRoute(
            driverId: user.id,
            driverName: user.name,
            driverRole: user.role.label,
            lat: fix?.lat,
            lng: fix?.lng,
            accuracy: fix?.accuracy,
          );
      await RouteVehicle.stamp(db,
          deliveryId: d.id,
          orgId: user.organizationId ?? '',
          userId: user.id,
          scannedReg: scannedReg);
      ref.invalidate(routeVehiclesProvider);
      if (await DuaSafar.enabled(db, user.organizationId)) {
        DuaSafar.play();
      } else {
        ref.read(soundControllerProvider.notifier).play(AppSound.routeStart);
      }
      if (!mounted) return;
      context.pushReplacement('/driver/free-route/${d.id}');
    } on StateError catch (e) {
      say(e.message);
      if (mounted) setState(() => _starting = false);
    } catch (_) {
      say(dt(ref, 'فری روٹ شروع نہیں ہو سکا۔ دوبارہ کوشش کریں',
          'Could not start a free route. Please try again.'));
      if (mounted) setState(() => _starting = false);
    }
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
            title: Bi.w('freeroute', color: DC.ink, urSize: 22, enSize: 12),
          ),
          body: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(children: [
              const Spacer(),
              Icon(Icons.add_road, size: 96, color: DC.blue),
              const SizedBox(height: 16),
              Bi.w('freehint',
                  color: DC.ink,
                  urSize: 22,
                  enSize: 13,
                  maxLines: 3,
                  align: TextAlign.center),
              const Spacer(),
              SafeArea(
                top: false,
                child: _starting
                    ? const SizedBox(
                        height: 56,
                        child: Center(child: CircularProgressIndicator()))
                    : SlideToConfirm(
                        rtl: driverTextDirection(ref.read(driverLangProvider)) ==
                            TextDirection.rtl,
                        key: const ValueKey('slide-start-free'),
                        label: 'Slide to start free route',
                        labelWidget: Bi.w('startfree',
                            color: Colors.white,
                            urSize: 19,
                            enSize: 11,
                            align: TextAlign.center),
                        icon: Icons.add_road,
                        color: DC.blue,
                        onConfirmed: _start,
                      ),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}
