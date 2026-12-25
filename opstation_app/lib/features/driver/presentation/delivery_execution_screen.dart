import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:printing/printing.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/services/device_gps_service.dart';
import '../../../core/services/sound_controller.dart';
import '../../../core/services/tts_service.dart';
import '../../../shared/widgets/slide_to_confirm.dart';
import 'delivery_bottom_action.dart';
import 'driver_issue_page.dart';
import 'driver_sos_pages.dart';
import 'driver_stop_screens.dart';
import '../ui/driver_colors.dart';
import '../ui/driver_i18n.dart';
import '../ui/driver_job_widgets.dart';
import '../ui/driver_widgets.dart';
import 'vehicle_scan_flow.dart';
import '../services/route_vehicle.dart';
import '../services/vehicle_scan_service.dart';
import '../services/dua_safar.dart';
import '../services/trip_distance.dart';
import 'driver_trip_ended.dart';
import '../../audit/data/audit_repository.dart';
import '../../auth/providers/auth_controller.dart';
import '../../customers/data/customer_repository.dart';
import '../../salesperson/models/customer.dart';
import '../../dispatch/data/delivery_repository.dart';
import '../../dispatch/models/delivery.dart';
import '../../dispatch/pdf/delivery_pdf_builder.dart';
import '../services/driver_report_context_builder.dart';
import '../../../shared/widgets/generating_overlay.dart';
import '../../uploads/data/upload_queue_repository.dart';
import '../../../core/database/app_database_provider.dart';

part 'driver_search_page.dart';
part 'driver_order_page.dart';

/// The stop-by-stop execution view for a driver.
///
/// On open, an `assigned` delivery is NOT auto-started — the driver
/// must slide-to-start. This is a deliberate commitment signal
/// (matching the slide-to-complete gesture at the end) and lets the
/// driver review the stops before locking themselves into the one-
/// active-per-driver rule.
///
/// When every stop is settled, the repo auto-completes the delivery.
/// The driver can also slide-to-complete early to close remaining
/// pending stops as failed with a system reason.
class DeliveryExecutionScreen extends ConsumerStatefulWidget {
  final String deliveryId;
  const DeliveryExecutionScreen({super.key, required this.deliveryId});

  @override
  ConsumerState<DeliveryExecutionScreen> createState() =>
      _DeliveryExecutionScreenState();
}

class _DeliveryExecutionScreenState
    extends ConsumerState<DeliveryExecutionScreen> {
  Delivery? _delivery;
  bool _loading = true;
  bool _starting = false;
  bool _ending = false;
  String? _startError;
  String?
      _currentId; // the stop the driver picked as current (otherwise the first pending one)
  bool _scanStart =
      false; // company setting: the driver scans the vehicle QR to start (replaces the slide)

  /// Pre-loaded snapshot of all customers, keyed by id. Used synchronously
  /// by stop cards to show the customer's saved address and to offer an
  /// "Open in Maps" action. Loaded once on screen open; staleness across
  /// customer edits is acceptable at this granularity.
  Map<String, Customer> _customerIndex = const {};

  final _scroll = ScrollController();
  late final TtsService _tts = ref.read(ttsProvider);
  String?
      _speakingText; // the sentence being read aloud (shown in the black strip)
  bool _speakingUrdu = false;
  int _speakToken =
      0; // a newer Listen / a stop makes an older one's end ignored
  bool?
      _urduVoice; // does the phone have an Urdu voice? (null = not checked yet)

  @override
  void dispose() {
    _speakToken++;
    _tts.stop();
    _scroll.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    final repo = ref.read(deliveryRepositoryProvider);
    final d = await repo.byId(widget.deliveryId);
    final scanStart = await VehicleScan.required(
      ref.read(appDatabaseProvider),
      ref.read(authControllerProvider).valueOrNull?.organizationId,
    );
    final allCustomers =
        await ref.read(customerRepositoryProvider).all(includeInactive: true);
    if (!mounted) return;
    setState(() {
      _delivery = d;
      _scanStart = scanStart;
      _customerIndex = {for (final c in allCustomers) c.id: c};
      _loading = false;
    });
    // The saved switch may be out of date (it was changed on the web a moment ago): read it
    // again and change the bottom bar when it differs.
    final org = ref.read(authControllerProvider).valueOrNull?.organizationId;
    final fresh = await VehicleScan.fetchSetting(
      ref.read(appDatabaseProvider),
      org,
    );
    if (fresh != null && mounted && fresh != _scanStart)
      setState(() => _scanStart = fresh);
    _checkVoice();
  }

  // ───────────── Listen (reads the stop aloud) ─────────────

  Future<void> _checkVoice() async {
    final ok = await _tts.hasVoice('ur-PK');
    if (mounted && _urduVoice != ok) setState(() => _urduVoice = ok);
  }

  /// Stops reading at once (the driver changed stop, marked it, opened another page or left).
  void _stopSpeech() {
    _speakToken++;
    _tts.stop();
    if (_speakingText != null && mounted) setState(() => _speakingText = null);
  }

  void _setCurrent(String id) {
    _stopSpeech();
    setState(() => _currentId = id);
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  /// What is read aloud for a stop: delivery or pickup, shop name, the cash to take (or credit, or no
  /// payment), then the office note. The same sentence is shown in the black strip.
  String _sentence(DeliveryStop s, bool urdu) {
    final pickup = s.isPickup;
    final cash = !pickup && s.paymentType == PaymentType.cash && s.amount > 0;
    final credit = !pickup && s.paymentType == PaymentType.credit;
    final note = (s.driverNote ?? '').trim();
    final amount = commas(s.amount);
    if (urdu) {
      return [
        pickup ? 'مال اٹھانا ہے۔' : 'ڈیلیوری دینی ہے۔',
        '${s.customerName}۔',
        if (cash)
          '$amount روپے کیش لینا ہے۔'
        else if (credit)
          'ادھار ہے، کیش نہیں لینا۔'
        else
          'کیش نہیں لینا۔',
        if (note.isNotEmpty) 'دفتر کا پیغام۔ $note',
      ].join(' ');
    }
    return [
      pickup ? 'Pickup.' : 'Delivery.',
      '${s.customerName}.',
      if (cash)
        'Collect $amount rupees cash.'
      else if (credit)
        'Credit. Do not collect cash.'
      else
        'No payment to collect.',
      if (note.isNotEmpty) 'Office note. $note',
    ].join(' ');
  }

  /// A tap on Listen always plays (it skips the "same text within 6 seconds" rule). Urdu is read only
  /// with an Urdu voice: without one nothing is read and the driver is told.
  Future<void> _onListen(DeliveryStop stop) async {
    final urdu = ref.read(driverLangProvider) != DriverLang.english;
    if (urdu && _urduVoice == false) {
      _snack('${urWord('nourdu')} / ${enWord('nourdu')}');
      return;
    }
    final text = _sentence(stop, urdu);
    final token = ++_speakToken;
    setState(() {
      _speakingText = text;
      _speakingUrdu = urdu;
    });
    final ok = await _tts.speak(
      text,
      lang: urdu ? 'ur-PK' : 'en-US',
      force: true,
      strict: urdu,
    );
    if (!mounted) return;
    if (!ok) {
      setState(() {
        _urduVoice = false;
        if (token == _speakToken) _speakingText = null;
      });
      _snack('${urWord('nourdu')} / ${enWord('nourdu')}');
      return;
    }
    if (token == _speakToken) setState(() => _speakingText = null);
  }

  /// Opens the phone's dialer with the customer's saved number (it never dials by itself).
  Future<void> _call(DeliveryStop stop) async {
    final phone = stop.isPickup
        ? ''
        : (_customerFor(stop.customerId)?.phone ?? '').trim();
    if (phone.isEmpty) return;
    try {
      final ok = await launchUrl(Uri(scheme: 'tel', path: phone));
      if (!ok) _snack('Could not open the dialer');
    } catch (_) {
      _snack('Could not open the dialer');
    }
  }

  // ───────────── Search and change order ─────────────

  Future<void> _openSearch(Delivery d) async {
    _stopSpeech();
    final picked = await Navigator.of(context).push<DeliveryStop>(
      MaterialPageRoute<DeliveryStop>(
        builder: (_) => _SearchPage(
          delivery: d,
          customers: _customerIndex,
          numberOf: _numberOf,
        ),
      ),
    );
    if (picked == null || !mounted) return;
    if (picked.status == DeliveryStopStatus.pending) {
      _setCurrent(picked.id);
      if (_scroll.hasClients) {
        _scroll.animateTo(
          0,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    } else {
      _showDetails(picked);
    }
  }

  /// Only the job's own driver, while it is assigned or running, with at least 2 stops still to do.
  bool _canReorder(Delivery d) {
    final user = ref.read(authControllerProvider).valueOrNull;
    return user != null &&
        user.id == d.driverId &&
        !d.isFreeRoute &&
        (d.status == DeliveryStatus.assigned ||
            d.status == DeliveryStatus.inProgress) &&
        d.stops.where((s) => s.status == DeliveryStopStatus.pending).length >=
            2;
  }

  Future<void> _openOrder(Delivery d) async {
    _stopSpeech();
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => _OrderPage(delivery: d, numberOf: _numberOf),
      ),
    );
    if (changed == true && mounted) {
      setState(() => _currentId =
          null); // the first pending stop in the new order is current
      await _reload();
    }
  }

  /// Triggered by the slide-to-start at the bottom of an assigned
  /// delivery. Flips status to in_progress and plays the route-start
  /// chime. Same error paths as the previous auto-start behavior —
  /// the one-active-per-driver rule still applies.
  String? _scannedReg;

  Future<void> _handleStart() async {
    if (_starting) return;
    setState(() => _starting = true);
    final repo = ref.read(deliveryRepositoryProvider);
    final user = ref.read(authControllerProvider).valueOrNull;
    final d = _delivery;
    if (d == null || user == null) {
      setState(() => _starting = false);
      return;
    }
    try {
      // Starting is instant: where the job starts (the report counts the way to the first stop) is
      // the phone's recent position when it has one, else taken a moment later. Nothing here waits
      // for GPS or for the network.
      final gps = ref.read(deviceGpsServiceProvider);
      final quick = await gps.getQuickFix();
      await repo.startDelivery(
        id: d.id,
        driverId: user.id,
        lat: quick?.lat,
        lng: quick?.lng,
        accuracy: quick?.accuracy,
      );
      // The vehicle is saved with the route the moment it starts (works without signal).
      await RouteVehicle.stamp(
        ref.read(appDatabaseProvider),
        deliveryId: d.id,
        orgId: user.organizationId ?? '',
        userId: user.id,
        scannedReg: _scannedReg,
      );
      ref.invalidate(routeVehiclesProvider);
      _quietly(ref.read(auditLoggerProvider).deliveryStarted(deliveryId: d.id));
      await _startSound();
      if (quick == null)
        _quietly(_recordLaterAt(repo, gps, d.id, isStart: true));
      await _reload();
    } catch (e) {
      setState(() {
        _startError = e.toString().replaceFirst('Bad state: ', '');
        _starting = false;
      });
    }
  }

  /// The start chime, or the dua for travelling when the company switch is on.
  Future<void> _startSound() async {
    final org = ref.read(authControllerProvider).valueOrNull?.organizationId;
    if (await DuaSafar.enabled(ref.read(appDatabaseProvider), org)) {
      DuaSafar.play();
    } else {
      ref.read(soundControllerProvider.notifier).play(AppSound.routeStart);
    }
  }

  /// Scan-to-start (company setting): scanning the vehicle QR assigns the vehicle to this driver
  /// and starts the job, in place of the slide.
  Future<void> _handleScanStart() async {
    if (_starting) return;
    setState(() => _startError = null);
    final v = await scanVehicleForStart(context, ref);
    if (v == null || !mounted) return;
    _scannedReg = '${v['reg_no'] ?? ''}';
    await _handleStart();
  }

  Future<void> _reload() async {
    final d =
        await ref.read(deliveryRepositoryProvider).byId(widget.deliveryId);
    if (!mounted) return;
    setState(() => _delivery = d);
  }

  Future<void> _exportPdf(Delivery d) async {
    final user = ref.read(authControllerProvider).valueOrNull;
    final orgName = user?.organizationName ?? 'Opstation';
    try {
      // The distances are worked out for the report (start, stops, way back); if that cannot be
      // done now the report is still made, without them.
      // "Generating report..." shows while the distances and the PDF are worked out.
      final bytes = await withGenerating(context, () async {
        DriverReportContext? route;
        try {
          route = await ref.read(driverReportContextBuilderProvider).build(d);
        } catch (_) {}
        return Uint8List.fromList(
          await DeliveryPdfBuilder.build(
            delivery: d,
            orgName: orgName,
            route: route,
          ),
        );
      });
      final filename =
          'delivery_${d.id.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_')}.pdf';
      await Printing.sharePdf(bytes: bytes, filename: filename);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('PDF error: $e')));
      }
    }
  }

  /// The phone's position for a stop: a recent one at once, a live one (a few seconds at most)
  /// only when there is none.
  Future<DeviceFix?> _stopFix() async {
    final quick = await ref
        .read(deviceGpsServiceProvider)
        .getQuickFix(maxAge: const Duration(minutes: 3));
    return quick ?? await _tryGps();
  }

  Future<DeviceFix?> _tryGps() async {
    try {
      return await ref
          .read(deviceGpsServiceProvider)
          .getFix(timeout: const Duration(seconds: 4));
    } catch (_) {
      return null;
    }
  }

  /// Compute the cloud paths for a list of local photo paths under a
  /// delivery stop. Returns local→remote pairs in input order so the
  /// caller can both store remotes on the row and queue uploads with
  /// the matching locals. See trip_controller.markVisit for the same
  /// pattern on the salesperson side.
  List<({String local, String remote})> _buildStopPhotoPaths({
    required DeliveryStop stop,
    required List<String> localPaths,
  }) {
    final user = ref.read(authControllerProvider).valueOrNull;
    final safeDriver = (user?.name ?? 'driver').replaceAll(
      RegExp(r'[^a-zA-Z0-9]'),
      '_',
    );
    final date = DateTime.now().toIso8601String().split('T').first;
    final stopIndex = _delivery?.stops.indexWhere((s) => s.id == stop.id) ?? 0;
    return [
      for (int i = 0; i < localPaths.length; i++)
        (
          local: localPaths[i],
          remote:
              'deliveries/${widget.deliveryId}/${safeDriver}_${date}_stop${stopIndex + 1}_$i.${localPaths[i].split('.').last}',
        ),
    ];
  }

  Future<void> _handleMarkDelivered(DeliveryStop stop) async {
    _stopSpeech();
    final result = await Navigator.of(context).push<DeliveredResult>(
      MaterialPageRoute<DeliveredResult>(
        builder: (_) => DeliveredScreen(
          stop: stop,
          deliveryId: widget.deliveryId,
          number: _numberOf(stop),
        ),
      ),
    );
    if (result == null) return;

    final fix = await _stopFix();
    final tgt = _targetLatLng(stop);
    final dist = (fix != null && tgt != null)
        ? _distanceMeters(fix.lat, fix.lng, tgt[0], tgt[1])
        : null;

    // Compute cloud paths up front. The row stores remote paths (so
    // the web admin can build URLs from them); the upload queue gets
    // local→remote pairs so it can find the file on disk to upload.
    final pathPairs = _buildStopPhotoPaths(
      stop: stop,
      localPaths: result.photoPaths,
    );
    final remotePaths = [for (final p in pathPairs) p.remote];

    try {
      await ref.read(deliveryRepositoryProvider).markStopDelivered(
            stopId: stop.id,
            cashReceived: result.cashReceived,
            lat: fix?.lat,
            lng: fix?.lng,
            distanceMeters: dist,
            photoPaths: remotePaths, // Cloud paths, not local
          );
      // Mark for sync — SyncController.flushPending picks this up after
      // network restores; pushAll handles it on login. SMS fires post-push,
      // not here. Raw SQL avoids needing a Drift import in this widget.
      await ref.read(appDatabaseProvider).customStatement(
        "UPDATE delivery_stops SET sync_status = 'pending' WHERE id = ?",
        [stop.id],
      );
      // Enqueue background uploads using the matching local→remote pairs.
      for (final pair in pathPairs) {
        await ref.read(uploadQueueRepositoryProvider).enqueue(
              localPath: pair.local,
              remotePath: pair.remote,
              bucket: 'opstation-photos',
              entityType: 'delivery_stop',
              entityId: stop.id,
            );
      }
      _quietly(
        ref.read(auditLoggerProvider).stopDelivered(
              deliveryId: widget.deliveryId,
              stopId: stop.id,
              customerName: stop.customerName,
              cashReceived: result.cashReceived,
            ),
      );
      // SMS firing moved to SyncController — fires after pushDeliveryStop
      // so offline-marked stops also notify the customer once synced.
      // Same gating as before (cashReceived > 0).
      final autoCompleted = await _maybeNotifyAutoComplete();
      ref
          .read(soundControllerProvider.notifier)
          .play(autoCompleted ? AppSound.routeEnd : AppSound.visitMarked);
      await _reload();
      await _showSaved(
        stop.isPickup ? SavedKind.pickedUp : SavedKind.delivered,
        result.cashReceived,
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  Future<void> _handleMarkFailed(DeliveryStop stop) async {
    _stopSpeech();
    final result = await Navigator.of(context).push<FailedResult>(
      MaterialPageRoute<FailedResult>(
        builder: (_) => NotDoneScreen(
          stop: stop,
          deliveryId: widget.deliveryId,
          number: _numberOf(stop),
        ),
      ),
    );
    if (result == null || result.reason.isEmpty) return;

    final fix = await _stopFix();
    final tgt = _targetLatLng(stop);
    final dist = (fix != null && tgt != null)
        ? _distanceMeters(fix.lat, fix.lng, tgt[0], tgt[1])
        : null;

    // Same pattern as _handleMarkDelivered — cloud paths to the row,
    // local→remote pairs to the upload queue.
    final pathPairs = _buildStopPhotoPaths(
      stop: stop,
      localPaths: result.photoPaths,
    );
    final remotePaths = [for (final p in pathPairs) p.remote];

    try {
      await ref.read(deliveryRepositoryProvider).markStopFailed(
            stopId: stop.id,
            reason: result.reason,
            lat: fix?.lat,
            lng: fix?.lng,
            distanceMeters: dist,
            photoPaths: remotePaths, // Cloud paths, not local
          );
      for (final pair in pathPairs) {
        await ref.read(uploadQueueRepositoryProvider).enqueue(
              localPath: pair.local,
              remotePath: pair.remote,
              bucket: 'opstation-photos',
              entityType: 'delivery_stop',
              entityId: stop.id,
            );
      }
      _quietly(
        ref.read(auditLoggerProvider).stopFailed(
              deliveryId: widget.deliveryId,
              stopId: stop.id,
              customerName: stop.customerName,
              reason: result.reason,
            ),
      );
      final autoCompleted = await _maybeNotifyAutoComplete();
      ref
          .read(soundControllerProvider.notifier)
          .play(autoCompleted ? AppSound.routeEnd : AppSound.visitMarked);
      await _reload();
      await _showSaved(SavedKind.notDone, null);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  /// Number of a stop on this screen and in the PDF: its place in the ordered list, from 1.
  /// (The saved sequence is not changed.)
  int _numberOf(DeliveryStop stop) {
    final i = _delivery?.stops.indexWhere((s) => s.id == stop.id) ?? -1;
    return i < 0 ? 1 : i + 1;
  }

  /// Full-screen green / red confirmation after a stop is saved (about 1.2 seconds), then the
  /// next stop is current. Shown after the stop is already saved on the phone.
  Future<void> _showSaved(SavedKind kind, int? cash) async {
    if (!mounted) return;
    setState(() => _currentId = null);
    await Navigator.of(
      context,
    ).push(savedRoute<void>(context, StopSavedScreen(kind: kind, cash: cash)));
  }

  /// Emits the 'delivery completed' audit line if the repo just flipped
  /// status to completed via auto-complete. Returns true when that
  /// transition happened so callers can play the route-end chime
  /// instead of the per-action tick.
  Future<bool> _maybeNotifyAutoComplete() async {
    final before = _delivery;
    final fresh =
        await ref.read(deliveryRepositoryProvider).byId(widget.deliveryId);
    if (before != null &&
        fresh != null &&
        before.status == DeliveryStatus.inProgress &&
        fresh.status == DeliveryStatus.completed) {
      _quietly(
        ref
            .read(auditLoggerProvider)
            .deliveryCompleted(deliveryId: fresh.id, early: false),
      );
      return true;
    }
    return false;
  }

  Future<void> _handleCompleteEarly() async {
    final d = _delivery;
    if (d == null) return;
    final remaining = d.pendingCount;
    if (remaining == 0) return;
    // The slide-to-complete gesture itself is the confirmation —
    // replaces the older tap-then-dialog flow. Slide commits
    // immediately on release at the right edge.
    try {
      final repo = ref.read(deliveryRepositoryProvider);
      final gps = ref.read(deviceGpsServiceProvider);
      final quick =
          await gps.getQuickFix(); // the return location, without waiting
      await repo.completeEarly(
        deliveryId: d.id,
        lat: quick?.lat,
        lng: quick?.lng,
        accuracy: quick?.accuracy,
      );
      _quietly(
        ref
            .read(auditLoggerProvider)
            .deliveryCompleted(deliveryId: d.id, early: true),
      );
      if (quick == null)
        _quietly(_recordLaterAt(repo, gps, d.id, isStart: false));
      ref.read(soundControllerProvider.notifier).play(AppSound.routeEnd);
      await _reload();
      await _showEnded(d.id); // the same "route completed" page as a normal end
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  /// The "route completed" page (after a normal end and after "end early"). OK goes to the home screen.
  Future<void> _showEnded(String id) async {
    final repo = ref.read(deliveryRepositoryProvider);
    final done = await repo.byId(id);
    if (done == null || !mounted) return;
    final db = ref.read(appDatabaseProvider);
    final km = await TripDistance.totalKmOrNull(db, done);
    final veh = await RouteVehicle.local(db, id) ??
        (ref.read(routeVehiclesProvider).valueOrNull ?? const {})[id];
    if (!mounted) return;
    final ok = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
          builder: (_) => DriverTripEnded(delivery: done, km: km, vehicle: veh)),
    );
    if (ok == true && mounted) context.go('/driver');
  }

  /// Slide to end job: every stop is settled. The point the driver is at is the return
  /// location (like a salesperson's route end), so the report can count the way back.
  Future<void> _handleEnd() async {
    if (_ending) return;
    final d = _delivery;
    if (d == null) return;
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
        accuracy: quick?.accuracy,
      );
      _quietly(
        ref
            .read(auditLoggerProvider)
            .deliveryCompleted(deliveryId: d.id, early: false),
      );
      ref.read(soundControllerProvider.notifier).play(AppSound.routeEnd);
      // No recent position at hand: it is taken a moment later and added to the job.
      if (quick == null)
        _quietly(_recordLaterAt(repo, gps, d.id, isStart: false));
      await _reload();
      // The route is over: the "route completed" page with the distance (from the recorded locations).
      await _showEnded(d.id);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$e'.replaceFirst('Bad state: ', ''))),
        );
      }
    } finally {
      if (mounted) setState(() => _ending = false);
    }
  }

  /// Runs something the driver does not need to wait for; a failure is not shown.
  void _quietly(Future<void> f) {
    f.catchError((_) {});
  }

  /// The start (or return) point of a job, when the phone had no recent position to give at the
  /// moment: a live fix, a few seconds later, recorded on the job.
  Future<void> _recordLaterAt(
    DeliveryRepository repo,
    DeviceGpsService gps,
    String id, {
    required bool isStart,
  }) async {
    final fix = await gps.getFix(timeout: const Duration(seconds: 20));
    if (fix == null) return;
    if (isStart) {
      await repo.recordStart(
        id,
        lat: fix.lat,
        lng: fix.lng,
        accuracy: fix.accuracy,
      );
    } else {
      await repo.recordEnd(
        id,
        lat: fix.lat,
        lng: fix.lng,
        accuracy: fix.accuracy,
      );
    }
  }

  Customer? _customerFor(String id) => _customerIndex[id];

  /// Target coordinates for a stop's geofence check: the snapshot stored on
  /// the stop (customer for a delivery, supplier for a pickup) if present,
  /// otherwise a live customer lookup for older rows. Returns [lat, lng] or
  /// null when no location is known.
  List<double>? _targetLatLng(DeliveryStop stop) {
    if (stop.targetLat != null && stop.targetLng != null) {
      return [stop.targetLat!, stop.targetLng!];
    }
    final c = _customerFor(stop.customerId);
    if (c != null && c.latitude != null && c.longitude != null) {
      return [c.latitude!, c.longitude!];
    }
    return null;
  }

  int _distanceMeters(double aLat, double aLng, double bLat, double bLng) {
    // Haversine, returns meters. Small angle math keeps it reasonable
    // over the ~100m distances that matter at customer stops.
    const earth = 6371000.0;
    final dLat = _deg(bLat - aLat);
    final dLng = _deg(bLng - aLng);
    final h = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(_deg(aLat)) *
            math.cos(_deg(bLat)) *
            math.sin(dLng / 2) *
            math.sin(dLng / 2);
    return (2 * earth * math.asin(math.sqrt(h))).round();
  }

  double _deg(double d) => d * math.pi / 180.0;

  DeliveryStop? _currentStop(Delivery d) {
    final pending =
        d.stops.where((s) => s.status == DeliveryStopStatus.pending).toList();
    if (pending.isEmpty) return null;
    if (_currentId != null) {
      for (final s in pending) {
        if (s.id == _currentId) return s;
      }
    }
    return pending.first; // the current stop is the first pending one
  }

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    if (_loading) {
      return const Scaffold(
        appBar: null,
        body: Center(child: CircularProgressIndicator()),
      );
    }
    final d = _delivery;
    if (d == null) {
      return Scaffold(
        appBar: AppBar(leading: const BackButton()),
        body: const Center(child: Text('Delivery not found.')),
      );
    }
    final stops = d.stops;
    final inProgress = d.status == DeliveryStatus.inProgress;
    final current = _currentStop(d);
    final user = ref.read(authControllerProvider).valueOrNull;
    final isThisDriver = user != null && user.id == d.driverId;
    final action = deliveryBottomAction(d, isThisDriver: isThisDriver);
    final others = [
      for (final s in stops)
        if (s.status == DeliveryStopStatus.pending && s.id != current?.id) s,
    ];
    final finished = [
      for (final s in stops)
        if (s.status != DeliveryStopStatus.pending) s,
    ];
    final done = d.status == DeliveryStatus.completed;
    final cancelled = d.status == DeliveryStatus.cancelled;

    return DriverScope(
        child: DriverDir(child: Scaffold(
        backgroundColor: DC.bg,
        appBar: AppBar(
          backgroundColor: DC.card,
          foregroundColor: DC.ink,
          surfaceTintColor: DC.card,
          toolbarHeight: 58,
          leading: const BackButton(),
          title: d.isFreeRoute
              ? Text(
                  d.jobNoun,
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w800,
                  ),
                )
              : Bi.w('job',
                  color: DC.ink,
                  urSize: 20,
                  enSize: 12,
                  onlyUrdu: true),
          actions: [
            _BarButton(
              icon: Icons.search,
              k: 'search',
              onTap: () => _openSearch(d),
            ),
            if (!done && _canReorder(d))
              _BarButton(
                icon: Icons.swap_vert,
                k: 'order',
                onTap: () => _openOrder(d),
              ),
            _BarButton(
              icon: Icons.report_problem_outlined,
              k: 'vehicle',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                    builder: (_) => const DriverIssuePage()),
              ),
            ),
            if (done)
              IconButton(
                icon: const Icon(Icons.picture_as_pdf_outlined, size: 26),
                tooltip: 'Export PDF',
                constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                onPressed: () => _exportPdf(d),
              ),
            const DriverSosButton(),
            const SizedBox(width: 4),
          ],
        ),
        body: RefreshIndicator(
          onRefresh: _reload,
          child: ListView(
            controller: _scroll,
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            children: [
              if (_startError != null)
                Container(
                  padding: const EdgeInsets.all(12),
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    color: DC.card,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: DC.red, width: 2),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.error, color: DC.red, size: 24),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          _startError!,
                          style: TextStyle(
                            fontSize: 14,
                            color: DC.ink,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              if (done) _EndPanel(d: d),
              if (cancelled) const _EndPanel.cancelled(),
              if (stops.isNotEmpty) ...[
                JobRoad(
                  stops: stops,
                  currentId: current?.id,
                  onTap: (s) {
                    if (s.status == DeliveryStopStatus.pending) {
                      _setCurrent(s.id);
                    } else {
                      _showDetails(s);
                    }
                  },
                ),
                const SizedBox(height: 12),
              ],
              JobCounters(d: d),
              if (d.outsideGeofenceCount > 0 || d.noLocationCount > 0)
                _FarLine(d: d),
              const SizedBox(height: 14),
              if (current != null) ...[
                _SectionLabel('next'),
                _CurrentCard(
                  stop: current,
                  number: _numberOf(current),
                  customer: _customerIndex[current.customerId],
                  speakingText: _speakingText,
                  speakingUrdu: _speakingUrdu,
                  noUrduVoice:
                      ref.watch(driverLangProvider) != DriverLang.english &&
                          _urduVoice == false,
                  onListen: () => _onListen(current),
                  onCall: () => _call(current),
                ),
                const SizedBox(height: 16),
              ],
              if (others.isNotEmpty) ...[
                _SectionLabel('others'),
                for (final s in others)
                  _CompactRow(
                    stop: s,
                    number: _numberOf(s),
                    onTap: () => _setCurrent(s.id),
                  ),
                const SizedBox(height: 12),
              ],
              if (finished.isNotEmpty) ...[
                _SectionLabel('finished'),
                for (final s in finished)
                  _FinishedRow(
                    stop: s,
                    number: _numberOf(s),
                    onTap: () => _showDetails(s),
                  ),
              ],
              // End early: at the very bottom of the scroll, not in the fixed bar.
              if (action == DeliveryBottomAction.complete) ...[
                const SizedBox(height: 18),
                _EndEarlyBlock(
                  remaining: d.pendingCount,
                  onConfirmed: _handleCompleteEarly,
                ),
              ],
            ],
          ),
        ),
        bottomNavigationBar: _buildBottomBar(d, action, current, inProgress),
      ),
    ));
  }

  /// Fixed bottom bar (at least 80 high):
  /// - every stop settled, job open -> green slider to END the job;
  /// - assigned -> blue slider to start, or the blue scan-QR button when the company uses scan-to-start;
  /// - in progress with a current stop -> small "not done" and large "delivered / picked up";
  /// - completed / cancelled -> nothing.
  /// Before the job starts the stops can be opened and read but not marked.
  Widget? _buildBottomBar(
    Delivery d,
    DeliveryBottomAction action,
    DeliveryStop? current,
    bool inProgress,
  ) {
    Widget bar(Widget child) => Material(
          color: DC.card,
          elevation: 10,
          child: SafeArea(
            top: false,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 80),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                child: Center(heightFactor: 1.0, child: child),
              ),
            ),
          ),
        );
    Widget sliderLabel(String key) => Padding(
          padding: const EdgeInsetsDirectional.only(start: 44),
          child: Bi.w(
            key,
            color: Colors.white,
            urSize: 18,
            enSize: 12,
            align: TextAlign.center,
          ),
        );

    switch (action) {
      case DeliveryBottomAction.end:
        return bar(
          SlideToConfirm(
            rtl: driverTextDirection(ref.read(driverLangProvider)) == TextDirection.rtl,
            key: const ValueKey('slide-end'),
            label: _ending ? 'Ending...' : 'Slide to end ${d.jobNounLower}',
            labelWidget: sliderLabel('slideend'),
            icon: Icons.sports_score,
            color: DC.green,
            onConfirmed: _handleEnd,
            disabled: _ending,
          ),
        );
      case DeliveryBottomAction.start:
        if (_scanStart) {
          return bar(
            SizedBox(
              width: double.infinity,
              height: 56,
              child: ElevatedButton(
                onPressed: _starting ? null : _handleScanStart,
                style: ElevatedButton.styleFrom(
                  backgroundColor: DC.blue,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(
                      Icons.qr_code_scanner,
                      size: 26,
                      color: Colors.white,
                    ),
                    const SizedBox(width: 12),
                    Flexible(
                      child: Bi.w(
                        'scanstart',
                        color: Colors.white,
                        urSize: 18,
                        enSize: 12,
                        align: TextAlign.center,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }
        return bar(
          SlideToConfirm(
            rtl: driverTextDirection(ref.read(driverLangProvider)) == TextDirection.rtl,
            // Distinct key: otherwise the "complete" slider that replaces this one inherits its fired state.
            key: const ValueKey('slide-start'),
            label:
                _starting ? 'Starting...' : 'Slide to start ${d.jobNounLower}',
            labelWidget: sliderLabel('slidestart'),
            icon: Icons.local_shipping,
            color: DC.blue,
            onConfirmed: _handleStart,
            disabled: _starting,
          ),
        );
      case DeliveryBottomAction.complete:
        if (current == null || !inProgress) return null;
        return bar(
          Row(
            children: [
              SizedBox(
                width: 100,
                height: 56,
                child: OutlinedButton(
                  onPressed: () => _handleMarkFailed(current),
                  style: OutlinedButton.styleFrom(
                    backgroundColor: DC.card,
                    foregroundColor: DC.red,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    side: const BorderSide(color: DC.red, width: 2),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      GoodsIcon(
                        badge: GoodsBadge.notDone,
                        size: 20,
                        color: DC.ink,
                      ),
                      Bi.w(
                        'notdone',
                        color: DC.red,
                        urSize: 13,
                        enSize: 10,
                        align: TextAlign.center,
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: SizedBox(
                  height: 56,
                  child: ElevatedButton(
                    onPressed: () => _handleMarkDelivered(current),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: DC.green,
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        GoodsIcon(
                          badge: current.isPickup
                              ? GoodsBadge.pickup
                              : GoodsBadge.delivered,
                          size: 26,
                          color: Colors.white,
                          onDark: true,
                        ),
                        const SizedBox(width: 12),
                        Flexible(
                          child: Bi.w(
                            current.isPickup ? 'pickedup' : 'delivered',
                            color: Colors.white,
                            urSize: 21,
                            enSize: 13,
                            align: TextAlign.center,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      case DeliveryBottomAction.none:
        return null;
    }
  }

  /// Details of a finished stop: reason, cash, shortage, photos, distance or no GPS, coordinates.
  void _showDetails(DeliveryStop s) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: DC.card,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (_) => DriverScope(
        child: DriverDir(child: _StopDetails(stop: s, number: _numberOf(s)),
        ),
      ),
    );
  }
}

// ───────────────────────────── pieces of the main screen ─────────────────────────────

class _SectionLabel extends StatelessWidget {
  final String k;
  const _SectionLabel(this.k);
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 8, top: 2),
        child: Bi.w(k, color: DC.ink, urSize: 20, enSize: 12),
      );
}

/// "Far from shop" / "No GPS" counts, only when there is something to flag.
class _FarLine extends StatelessWidget {
  final Delivery d;
  const _FarLine({required this.d});

  @override
  Widget build(BuildContext context) {
    // "No GPS" only when the phone itself could not get a position at the stop (captured latitude
    // and longitude empty); a customer with no saved location is "no address saved".
    bool isNoLoc(DeliveryStop x) =>
        x.verification == DeliveryStopVerification.noLocation;
    final noGpsN = d.stops
        .where((x) =>
            isNoLoc(x) && (x.capturedLat == null || x.capturedLng == null))
        .length;
    final noAddrN = d.stops
        .where(
            (x) => isNoLoc(x) && x.capturedLat != null && x.capturedLng != null)
        .length;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Wrap(
        spacing: 14,
        runSpacing: 6,
        children: [
          if (d.outsideGeofenceCount > 0)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.location_searching, size: 22, color: DC.ink),
                const SizedBox(width: 6),
                Text(
                  '${d.outsideGeofenceCount}  ',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    color: DC.ink,
                  ),
                ),
                Bi.w(
                  'far',
                  color: DC.ink,
                  urSize: 15,
                  enSize: 11,
                  shrink: false,
                ),
              ],
            ),
          if (noGpsN > 0)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.location_off, size: 22, color: DC.ink),
                const SizedBox(width: 6),
                Text(
                  '$noGpsN  ',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    color: DC.ink,
                  ),
                ),
                Bi.w('nogps',
                    color: DC.ink, urSize: 15, enSize: 11, shrink: false),
              ],
            ),
          if (noAddrN > 0)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.wrong_location, size: 22, color: DC.ink),
                const SizedBox(width: 6),
                Text(
                  '$noAddrN  ',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    color: DC.ink,
                  ),
                ),
                Bi.w('noaddr',
                    color: DC.ink, urSize: 15, enSize: 11, shrink: false),
              ],
            ),
        ],
      ),
    );
  }
}

/// Completed: a large green panel with the flag and the cash collected in yellow.
/// Cancelled: the same place, in grey.
class _EndPanel extends ConsumerWidget {
  final Delivery? d;
  final bool isCancelled;
  const _EndPanel({required Delivery this.d}) : isCancelled = false;
  const _EndPanel.cancelled()
      : d = null,
        isCancelled = true;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (isCancelled) {
      return Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          color: DC.grey,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          children: [
            Icon(Icons.cancel, size: 52, color: DC.ink),
            const SizedBox(width: 14),
            Expanded(
              child: Bi.w('cancelled', color: DC.ink, urSize: 28, enSize: 16),
            ),
          ],
        ),
      );
    }
    final del = d!;
    final vehicle =
        (ref.watch(routeVehiclesProvider).valueOrNull ?? const {})[del.id];
    final hasCash = del.stops.any((s) => s.paymentType == PaymentType.cash);
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: DC.green,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.sports_score, size: 44, color: Colors.white),
              const SizedBox(width: 14),
              Expanded(
                child: Bi.w(
                  'jobdone',
                  color: Colors.white,
                  urSize: 26,
                  enSize: 16,
                ),
              ),
              if ((vehicle ?? '').isNotEmpty)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                      border: Border.all(color: Colors.white70),
                      borderRadius: BorderRadius.circular(6)),
                  child: LtrText(vehicle!,
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w700)),
                ),
            ],
          ),
          if (hasCash) ...[
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: DC.yellow,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Row(
                children: [
                  const Icon(Icons.payments, size: 26, color: DC.dk),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Bi.w(
                      'totalcash',
                      color: DC.dk,
                      urSize: 17,
                      enSize: 11,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: LtrText(
                        rs(del.cashCollected),
                        style: const TextStyle(
                          fontSize: 30,
                          fontWeight: FontWeight.w900,
                          color: DC.dk,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Opens Google Maps (or the system default) for navigation to a stop: the coordinates saved on
/// the stop (a customer, or a supplier for a pickup), else the customer's, else a search by address.
Future<void> _openStopInMaps(
  BuildContext context,
  DeliveryStop stop,
  Customer? customer,
) async {
  Uri? uri;
  if (stop.targetLat != null && stop.targetLng != null) {
    uri = Uri.parse(
      'https://www.google.com/maps/search/?api=1&query=${stop.targetLat},${stop.targetLng}',
    );
  } else if (customer != null &&
      customer.latitude != null &&
      customer.longitude != null) {
    uri = Uri.parse(
      'https://www.google.com/maps/search/?api=1&query=${customer.latitude},${customer.longitude}',
    );
  } else if (customer != null && customer.address.trim().isNotEmpty) {
    uri = Uri.parse(
      'https://www.google.com/maps/search/?api=1&query=${Uri.encodeComponent(customer.address)}',
    );
  }
  if (uri == null) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          stop.isPickup
              ? 'No location saved for this supplier.'
              : 'No location or address saved for this customer.',
        ),
      ),
    );
    return;
  }
  try {
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Could not open maps.')));
    }
  }
}

/// The location button works only when the party has saved coordinates (an address alone is not enough).
bool _canOpenMaps(DeliveryStop s, Customer? c) =>
    (s.targetLat != null && s.targetLng != null) ||
    (c != null && c.latitude != null && c.longitude != null);

/// Call: white with a blue border and the call icon; grey with "No number" when there is no number.
/// It opens the phone's dialer; it never dials by itself.
class _CallButton extends StatelessWidget {
  final bool enabled;
  final VoidCallback onTap;
  const _CallButton({required this.enabled, required this.onTap});

  @override
  Widget build(BuildContext context) {
    if (!enabled) {
      return Container(
        decoration: BoxDecoration(
          color: DC.grey,
          borderRadius: BorderRadius.circular(14),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.phone_disabled, size: 22, color: DC.mute),
            Bi.w(
              'nonum',
              color: DC.mute,
              urSize: 13,
              enSize: 10,
              align: TextAlign.center,
            ),
          ],
        ),
      );
    }
    return OutlinedButton(
      onPressed: onTap,
      style: OutlinedButton.styleFrom(
        backgroundColor: DC.card,
        foregroundColor: DC.blue,
        padding: const EdgeInsets.symmetric(horizontal: 4),
        side: const BorderSide(color: DC.blue, width: 2),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.call, size: 22, color: DC.blue),
          Bi.w(
            'call',
            color: DC.blue,
            urSize: 13,
            enSize: 10,
            align: TextAlign.center,
          ),
        ],
      ),
    );
  }
}

/// A small app-bar button: an icon with its word under it.
class _BarButton extends ConsumerWidget {
  final IconData icon;
  final String k;
  final VoidCallback onTap;
  const _BarButton({required this.icon, required this.k, required this.onTap});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // In "Urdu + English" the small buttons show only the Urdu word (the bar must fit 360 px).
    final lang = ref.watch(driverLangProvider);
    final word = lang == DriverLang.english
        ? Text(enWord(k),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
                fontSize: 10, fontWeight: FontWeight.w700, color: DC.ink))
        : Text(urWord(k),
            maxLines: 1,
            textAlign: TextAlign.center,
            textDirection: TextDirection.rtl,
            style: TextStyle(
                fontFamily: kUrduFont,
                fontSize: 15,
                height: 1.4,
                fontWeight: FontWeight.w700,
                color: DC.ink));
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: SizedBox(
        width: 48,
        height: 52,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 24, color: DC.ink),
            FittedBox(fit: BoxFit.scaleDown, child: word),
          ],
        ),
      ),
    );
  }
}

/// The one large card for the current stop.
class _CurrentCard extends StatelessWidget {
  final DeliveryStop stop;
  final int number;
  final Customer? customer;
  final String? speakingText;
  final bool speakingUrdu;
  final bool noUrduVoice;
  final VoidCallback onListen;
  final VoidCallback onCall;
  const _CurrentCard({
    required this.stop,
    required this.number,
    required this.customer,
    required this.speakingText,
    required this.speakingUrdu,
    required this.noUrduVoice,
    required this.onListen,
    required this.onCall,
  });

  @override
  Widget build(BuildContext context) {
    final pickup = stop.isPickup;
    final accent = pickup ? DC.purple : DC.blue;
    final address = customer?.address.trim() ?? '';
    final hasMap = _canOpenMaps(stop, customer);
    final cash =
        !pickup && stop.paymentType == PaymentType.cash && stop.amount > 0;
    // suppliers' numbers are not on the driver's phone: a pickup never has one
    final hasPhone = !pickup && (customer?.phone.trim().isNotEmpty ?? false);

    return Container(
      decoration: BoxDecoration(
        color: DC.card,
        borderRadius: BorderRadius.circular(20),
        boxShadow: const [
          BoxShadow(
            color: Color(0x1A0F172A),
            blurRadius: 10,
            offset: Offset(0, 3),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // coloured strip: blue = delivery, purple = pickup
          Container(
            color: accent,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
            child: Row(
              children: [
                Container(
                  width: 32,
                  height: 32,
                  alignment: Alignment.center,
                  decoration: const BoxDecoration(
                    color: Colors.white,
                    shape: BoxShape.circle,
                  ),
                  child: Text(
                    '$number',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w900,
                      color: accent,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                pickup
                    ? const GoodsIcon(
                        badge: GoodsBadge.pickup,
                        size: 26,
                        color: Colors.white,
                        onDark: true,
                      )
                    : TruckIcon(
                        size: 28,
                        color: Colors.white,
                      ),
                const SizedBox(width: 10),
                Expanded(
                  child: Bi.w(
                    pickup ? 'pickup' : 'delivery',
                    color: Colors.white,
                    urSize: 16,
                    enSize: 11,
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Ltr(
                        child: Text(
                          stop.customerName,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w900,
                            color: DC.ink,
                            height: 1.2,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Tooltip(
                      message: 'سنیں / Listen',
                      child: Material(
                        color: noUrduVoice ? DC.grey : DC.black,
                        borderRadius: BorderRadius.circular(14),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: onListen,
                          child: SizedBox(
                            width: 46,
                            height: 46,
                            child: Icon(
                              noUrduVoice ? Icons.volume_off : Icons.volume_up,
                              size: 26,
                              color: noUrduVoice ? DC.mute : Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                if (speakingText != null)
                  Container(
                    margin: const EdgeInsets.only(top: 8),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: DC.black,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Padding(
                          padding: EdgeInsets.only(top: 6),
                          child: Icon(
                            Icons.volume_up,
                            size: 22,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            speakingText!,
                            textDirection: speakingUrdu
                                ? TextDirection.rtl
                                : TextDirection.ltr,
                            style: TextStyle(
                              fontFamily: speakingUrdu ? kUrduFont : null,
                              fontSize: 16,
                              height: speakingUrdu ? 1.9 : 1.3,
                              color: Colors.white,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (stop.driverNote != null &&
                    stop.driverNote!.trim().isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: DC.black,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(
                          Icons.campaign,
                          size: 26,
                          color: Colors.white,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            stop.driverNote!,
                            style: const TextStyle(
                              fontSize: 16,
                              color: Colors.white,
                              fontWeight: FontWeight.w700,
                              height: 1.3,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                // map button (wide, left) and call button (right, about 96 wide, same height)
                SizedBox(
                  height: 52,
                  child: Row(
                    children: [
                      Expanded(
                        child: hasMap
                            ? SizedBox(
                                height: 52,
                                child: ElevatedButton(
                                  onPressed: () =>
                                      _openStopInMaps(context, stop, customer),
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: DC.blue,
                                    foregroundColor: Colors.white,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(14),
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      const Icon(
                                        Icons.navigation,
                                        size: 26,
                                        color: Colors.white,
                                      ),
                                      const SizedBox(width: 10),
                                      Flexible(
                                        child: Bi.w(
                                          'maps',
                                          color: Colors.white,
                                          urSize: 17,
                                          enSize: 11,
                                          align: TextAlign.center,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              )
                            : Container(
                                height: 52,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                decoration: BoxDecoration(
                                  color: DC.grey,
                                  borderRadius: BorderRadius.circular(14),
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      Icons.location_off,
                                      size: 28,
                                      color: DC.ink,
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Bi.w(
                                        'noaddr',
                                        color: DC.ink,
                                        urSize: 17,
                                        enSize: 11,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 88,
                        height: 52,
                        child: _CallButton(enabled: hasPhone, onTap: onCall),
                      ),
                    ],
                  ),
                ),
                // money row: only when cash is to be taken (nothing for credit or no payment)
                if (cash)
                  Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: DC.yellow,
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Row(
                          children: [
                            const Icon(Icons.payments, size: 28, color: DC.dk),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Bi.w(
                                'takecash',
                                color: DC.dk,
                                urSize: 16,
                                enSize: 11,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: LtrText(
                                  rs(stop.amount),
                                  style: const TextStyle(
                                    fontSize: 26,
                                    fontWeight: FontWeight.w900,
                                    color: DC.dk,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      )),
                const SizedBox(height: 10),
                if (stop.customerCode.trim().isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      stop.customerCode,
                      textDirection: TextDirection.ltr,
                      style: TextStyle(
                        fontSize: 12,
                        color: DC.mute,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                const SizedBox(height: 4),
                if (address.isNotEmpty)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.location_on, size: 18, color: DC.mute),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Ltr(
                          child: Text(
                            address,
                            style: TextStyle(
                              fontSize: 13,
                              color: DC.mute,
                              height: 1.25,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                if (stop.itemDescription.trim().isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      GoodsIcon(
                        badge:
                            pickup ? GoodsBadge.pickup : GoodsBadge.delivered,
                        size: 20,
                        color: DC.mute,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Ltr(
                          child: Text(
                            stop.itemDescription,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: DC.mute,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                if (stop.soInvoiceNumber != null &&
                    stop.soInvoiceNumber!.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Icon(Icons.receipt_long, size: 18, color: DC.mute),
                      const SizedBox(width: 8),
                      Flexible(
                        child: LtrText(
                          stop.soInvoiceNumber!,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: DC.mute,
                            fontFamily: 'monospace',
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// A pending stop that is not the current one: tapping it makes it current.
class _CompactRow extends StatelessWidget {
  final DeliveryStop stop;
  final int number;
  final VoidCallback onTap;
  const _CompactRow({
    required this.stop,
    required this.number,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cash = !stop.isPickup &&
        stop.paymentType == PaymentType.cash &&
        stop.amount > 0;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: DC.card,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 64),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                StopDot(stop: stop, number: number),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    stop.customerName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: DC.ink,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                stop.isPickup
                    ? const GoodsIcon(
                        badge: GoodsBadge.pickup,
                        size: 24,
                        color: DC.purple,
                      )
                    : TruckIcon(
                        size: 26,
                        color: DC.blue,
                      ),
                if (cash) ...[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: DC.yellow,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: LtrText(
                      rs(stop.amount),
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w900,
                        color: DC.dk,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The failure reason as shown: the saved English text translated for display; a note after "Other:".
class _ReasonText extends StatelessWidget {
  final String reason;
  final Color? colorOverride;
  const _ReasonText(this.reason, {Color? color}) : colorOverride = color;

  @override
  Widget build(BuildContext context) {
    final color = colorOverride ?? DC.ink;
    final isOther = reason.startsWith('Other');
    final base = isOther ? 'Other' : reason;
    final note = isOther && reason.length > 6
        ? reason.substring(reason.indexOf(':') + 1).trim()
        : '';
    final key = kReasonKeys[base];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (key != null)
          Bi.w(key, color: color, urSize: 16, enSize: 11)
        else
          Text(
            reason,
            style: TextStyle(
              fontSize: 14,
              color: color,
              fontWeight: FontWeight.w700,
            ),
          ),
        if (note.isNotEmpty)
          Text(
            note,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 13, color: color),
          ),
      ],
    );
  }
}

/// A finished stop: green border when done, red when not done; the amount collected and the
/// amount short, or the reason with its icon. Tap for the details.
class _FinishedRow extends StatelessWidget {
  final DeliveryStop stop;
  final int number;
  final VoidCallback onTap;
  const _FinishedRow({
    required this.stop,
    required this.number,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final ok = stop.status == DeliveryStopStatus.delivered;
    final short = ok &&
            stop.paymentType == PaymentType.cash &&
            stop.cashReceived != null &&
            stop.cashReceived! < stop.amount
        ? stop.amount - stop.cashReceived!
        : 0;
    final reason = stop.failureReason;
    final ri = reason == null ? null : reasonIconFor(reason);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: DC.card,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 64),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: ok ? DC.green : DC.red, width: 2.5),
            ),
            child: Row(
              children: [
                StopDot(stop: stop, number: number),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        stop.customerName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                          color: DC.ink,
                        ),
                      ),
                      const SizedBox(height: 4),
                      if (ok && stop.isVisit)
                        Bi.w('visited', color: DC.green, urSize: 15, enSize: 11)
                      else if (ok)
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            if (stop.cashReceived != null &&
                                stop.paymentType == PaymentType.cash)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: DC.yellow,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(
                                      Icons.payments,
                                      size: 16,
                                      color: DC.dk,
                                    ),
                                    const SizedBox(width: 4),
                                    LtrText(
                                      rs(stop.cashReceived!),
                                      style: const TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w900,
                                        color: DC.dk,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            if (short > 0)
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(
                                    Icons.remove_circle,
                                    size: 18,
                                    color: DC.red,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    '${enWord('short')} ${rs(short)}',
                                    style: const TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w800,
                                      color: DC.red,
                                    ),
                                  ),
                                ],
                              ),
                            Bi.w(
                              stop.isPickup ? 'pickedup' : 'delivered',
                              color: DC.green,
                              urSize: 14,
                              enSize: 10,
                              shrink: false,
                            ),
                          ],
                        )
                      else if (reason != null)
                        Row(
                          children: [
                            BadgedIcon(
                              icon: ri!.icon,
                              badge: ri.badge,
                              size: 24,
                              color: DC.ink,
                              badgeBg: DC.ink,
                            ),
                            const SizedBox(width: 8),
                            Expanded(child: _ReasonText(reason)),
                          ],
                        )
                      else
                        Bi.w('notdone', color: DC.red, urSize: 14, enSize: 10),
                    ],
                  ),
                ),
                Icon(Icons.chevron_right, size: 26, color: DC.mute),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Details of a finished stop.
class _StopDetails extends StatelessWidget {
  final DeliveryStop stop;
  final int number;
  const _StopDetails({required this.stop, required this.number});

  @override
  Widget build(BuildContext context) {
    final ok = stop.status == DeliveryStopStatus.delivered;
    final short = ok &&
            stop.paymentType == PaymentType.cash &&
            stop.cashReceived != null &&
            stop.cashReceived! < stop.amount
        ? stop.amount - stop.cashReceived!
        : 0;
    final v = stop.verification;
    final far = v == DeliveryStopVerification.outside;
    final noGps = v == DeliveryStopVerification.noLocation;
    final noPhoneGps = stop.capturedLat == null || stop.capturedLng == null;
    final dist = stop.distanceMeters;
    final distText = dist == null
        ? ''
        : (dist >= 1000 ? '${(dist / 1000).toStringAsFixed(1)} km' : '$dist m');
    final reason = stop.failureReason;
    final ri = reason == null ? null : reasonIconFor(reason);
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(18, 18, 18, 22),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                StopDot(stop: stop, number: number, size: 44),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    stop.customerName,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w900,
                      color: DC.ink,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            if (ok)
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: DC.green,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  children: [
                    GoodsIcon(
                      badge: stop.isPickup
                          ? GoodsBadge.pickup
                          : GoodsBadge.delivered,
                      size: 28,
                      color: Colors.white,
                      onDark: true,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: stop.isVisit
                          ? Bi.w(
                              'visited',
                              color: Colors.white,
                              urSize: 19,
                              enSize: 12,
                            )
                          : Bi.w(
                              stop.isPickup ? 'pickedup' : 'delivered',
                              color: Colors.white,
                              urSize: 19,
                              enSize: 12,
                            ),
                    ),
                  ],
                ),
              )
            else
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: DC.red,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  children: [
                    const GoodsIcon(
                      badge: GoodsBadge.notDone,
                      size: 28,
                      color: Colors.white,
                      onDark: true,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Bi.w(
                        'notdone',
                        color: Colors.white,
                        urSize: 19,
                        enSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
            if (reason != null) ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  BadgedIcon(
                    icon: ri!.icon,
                    badge: ri.badge,
                    size: 26,
                    color: DC.ink,
                    badgeBg: DC.ink,
                  ),
                  const SizedBox(width: 12),
                  Expanded(child: _ReasonText(reason)),
                ],
              ),
            ],
            if (ok &&
                stop.cashReceived != null &&
                stop.paymentType == PaymentType.cash) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: DC.yellow,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.payments, size: 26, color: DC.dk),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Bi.w(
                        'cashone',
                        color: DC.dk,
                        urSize: 17,
                        enSize: 11,
                      ),
                    ),
                    LtrText(
                      rs(stop.cashReceived!),
                      style: const TextStyle(
                        fontSize: 26,
                        fontWeight: FontWeight.w900,
                        color: DC.dk,
                      ),
                    ),
                  ],
                ),
              ),
              if (short > 0)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Row(
                    children: [
                      const Icon(Icons.remove_circle, size: 24, color: DC.red),
                      const SizedBox(width: 8),
                      Bi.w(
                        'short',
                        color: DC.red,
                        urSize: 17,
                        enSize: 11,
                        shrink: false,
                      ),
                      const SizedBox(width: 8),
                      LtrText(
                        rs(short),
                        style: const TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w900,
                          color: DC.red,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
            if (stop.photoPaths.isNotEmpty) ...[
              const SizedBox(height: 14),
              Row(
                children: [
                  Icon(Icons.photo_camera, size: 24, color: DC.ink),
                ],
              ),
              const SizedBox(height: 6),
              SettledPhotoStrip(paths: stop.photoPaths),
            ],
            if (far || noGps) ...[
              const SizedBox(height: 14),
              Row(
                children: [
                  Icon(
                    far
                        ? Icons.location_searching
                        : (noPhoneGps
                            ? Icons.location_off
                            : Icons.wrong_location),
                    size: 26,
                    color: DC.ink,
                  ),
                  const SizedBox(width: 10),
                  Bi.w(
                    // phone had no GPS: "no GPS"; the customer has no saved location: "no address saved"
                    far ? 'far' : (noPhoneGps ? 'nogps' : 'noaddr'),
                    color: DC.ink,
                    urSize: 17,
                    enSize: 11,
                    shrink: false,
                  ),
                  if (far && distText.isNotEmpty) ...[
                    const SizedBox(width: 10),
                    Text(
                      distText,
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w900,
                        color: DC.ink,
                      ),
                    ),
                  ],
                ],
              ),
            ],
            if (stop.capturedLat != null && stop.capturedLng != null) ...[
              const SizedBox(height: 14),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: CoordsButton(
                  lat: stop.capturedLat!,
                  lng: stop.capturedLng!,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// End early: a red slider with one red box per remaining stop and the words that they will be
/// marked not done. Same handler as the old "Slide to complete".
class _EndEarlyBlock extends StatelessWidget {
  final int remaining;
  final VoidCallback onConfirmed;
  const _EndEarlyBlock({required this.remaining, required this.onConfirmed});

  @override
  Widget build(BuildContext context) {
    const maxBoxes = 6;
    final shown = remaining > maxBoxes ? maxBoxes : remaining;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: DC.card,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: DC.red, width: 2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (var i = 0; i < shown; i++)
                const GoodsIcon(
                  badge: GoodsBadge.notDone,
                  size: 28,
                  color: DC.red,
                ),
              if (remaining > maxBoxes)
                Text(
                  '+${remaining - maxBoxes}',
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w900,
                    color: DC.red,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Bi(
            ur: 'باقی $remaining رہ جائیں گے',
            en: '$remaining will be marked not done',
            color: DC.ink,
            urSize: 17,
            enSize: 12,
          ),
          const SizedBox(height: 10),
          SlideToConfirm(
            rtl: Directionality.of(context) == TextDirection.rtl,
            key: const ValueKey('slide-complete'),
            label: 'Slide to complete ($remaining remaining)',
            labelWidget: Padding(
              padding: const EdgeInsetsDirectional.only(start: 44),
              child: Bi.w(
                'endnow',
                color: Colors.white,
                urSize: 18,
                enSize: 12,
                align: TextAlign.center,
              ),
            ),
            icon: Icons.sports_score,
            color: DC.red,
            onConfirmed: onConfirmed,
          ),
        ],
      ),
    );
  }
}
