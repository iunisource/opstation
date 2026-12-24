import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:geolocator/geolocator.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/database/app_database_provider.dart';
import '../../../core/sync/sync_controller.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/services/sound_controller.dart';
import '../../../core/services/device_gps_service.dart';
import '../../../shared/widgets/update_app_banner.dart'
    show appUpdateNeededProvider, sessionLostProvider;
import '../../../core/supabase/supabase_pull_service.dart';
import '../../auth/providers/auth_controller.dart';
import '../../dispatch/data/delivery_repository.dart';
import '../../dispatch/models/delivery.dart';
import '../../auth/models/user_role.dart';
import '../../team/data/team_repository.dart';
import '../services/vehicle_scan_service.dart';
import '../services/dua_safar.dart';
import '../ui/driver_colors.dart';
import '../ui/driver_i18n.dart';
import '../ui/driver_job_widgets.dart';
import '../ui/driver_widgets.dart';
import 'driver_issue_page.dart';
import 'driver_location_prompt.dart';
import 'driver_sos_pages.dart';
import 'driver_settings_page.dart';
import 'driver_stop_screens.dart';
import 'vehicle_scan_flow.dart';

part 'driver_home_parts.dart';

/// Driver's daily home: assigned & in-progress deliveries at top,
/// recent history at the bottom.
///
/// Business rule enforced in the repository: one delivery can be
/// in_progress at a time per driver. If one's active, other assigned
/// ones show as visually blocked until it's done.
/// Reactive driver-home data: watches the driver's deliveries in local Drift
/// and partitions them into assigned / in-progress / recent-completed. Emits a
/// fresh value whenever local deliveries change (e.g. after an FCM-triggered
/// pull writes a newly-assigned row) — so the home auto-loads new jobs without
/// a manual refresh.
final driverHomeStreamProvider =
    StreamProvider.autoDispose<_DriverHomeData>((ref) {
  final user = ref.watch(authControllerProvider).valueOrNull;
  if (user == null) {
    return Stream.value(const _DriverHomeData(
        assigned: [], inProgress: null, recentCompleted: []));
  }
  final repo = ref.watch(deliveryRepositoryProvider);
  final now = DateTime.now();
  final fromDate =
      DateTime(now.year, now.month, now.day).subtract(const Duration(days: 6));
  return repo.watchList(driverId: user.id).map((all) {
    final assigned =
        all.where((d) => d.status == DeliveryStatus.assigned).toList();
    Delivery? active;
    for (final d in all) {
      if (d.status == DeliveryStatus.inProgress) {
        active = d;
        break;
      }
    }
    final completed = all
        .where((d) =>
            (d.status == DeliveryStatus.completed ||
                d.status == DeliveryStatus.cancelled) &&
            d.createdAt.isAfter(fromDate))
        .toList();
    return _DriverHomeData(
      assigned: assigned,
      inProgress: active,
      recentCompleted: completed,
    );
  });
});

class DriverHomeScreen extends ConsumerStatefulWidget {
  const DriverHomeScreen({super.key});

  @override
  ConsumerState<DriverHomeScreen> createState() => _DriverHomeScreenState();
}

class _DriverHomeScreenState extends ConsumerState<DriverHomeScreen>
    with WidgetsBindingObserver {
  // Throttle resume pulls: the OS can fire resumed several times in a row.
  DateTime? _lastResumePull;

  // The driver's own jobs are refreshed by themselves: a small pull every 20 seconds while this
  // screen is open, and at once when the server says one of his jobs changed (realtime).
  Timer? _poll;
  Timer? _debounce;
  RealtimeChannel? _jobsChannel;
  bool _pulling = false;
  bool _firstPullDone = false; // jobs found by the first pull are not "new"

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startAutoRefresh();
    // Catch up on anything assigned while the screen was not mounted (e.g.
    // the push arrived while the app was closed and the driver opened it
    // from the launcher instead of the banner).
    WidgetsBinding.instance.addPostFrameCallback((_) => _pullOnResume());
    // Proactively ask for GPS permission on first login as a driver,
    // so the mid-delivery permission prompt (on first Mark delivered /
    // Mark failed tap) doesn't interrupt the driver's workflow.
    //
    // Gated by a per-user config flag so we only ever ask once per
    // account. If the driver dismisses, we don't nag on subsequent
    // opens — they'll get the native OS prompt on first stop action
    // anyway. That's the fallback, not the happy path.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _maybePromptForGps();
    });
  }

  Future<void> _maybePromptForGps() async {
    final user = ref.read(authControllerProvider).valueOrNull;
    if (user == null) return;
    final db = ref.read(appDatabaseProvider);
    final key = 'driver.gps_prompt_shown.${user.id}';
    final already = await db.getConfig(key);
    if (already == '1') return;

    // If the OS has already granted permission (e.g. from a previous
    // install that shared the grant), we can mark shown without
    // bothering the user.
    final current = await Geolocator.checkPermission();
    if (current == LocationPermission.always ||
        current == LocationPermission.whileInUse) {
      await db.setConfig(key, '1');
      return;
    }

    if (!mounted) return;
    final proceed = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        fullscreenDialog: true,
        builder: (_) => const DriverLocationPrompt(),
      ),
    );

    // Record that we prompted either way, to avoid re-asking next open.
    await db.setConfig(key, '1');

    if (proceed == true) {
      try {
        // Triggers the native OS permission prompt if not yet granted.
        await Geolocator.requestPermission();
      } catch (_) {
        // Swallow — driver can still work without GPS; stops just won't
        // have coords attached.
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    _debounce?.cancel();
    final ch = _jobsChannel;
    if (ch != null) {
      try {
        Supabase.instance.client.removeChannel(ch);
      } catch (_) {}
    }
    super.dispose();
  }

  void _startAutoRefresh() {
    _poll = Timer.periodic(const Duration(seconds: 20), (_) => _pullMine());
    final uid = ref.read(authControllerProvider).valueOrNull?.id;
    if (uid == null) return;
    try {
      // Needs the deliveries table in the realtime publication (driver_free_route.sql); without it
      // the 20-second pull above does the job.
      _jobsChannel = Supabase.instance.client
          .channel('driver_jobs_$uid')
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'deliveries',
            filter: PostgresChangeFilter(
                type: PostgresChangeFilterType.eq,
                column: 'driver_id',
                value: uid),
            callback: (_) {
              // The dispatcher adds the job's stops a moment after the job itself.
              _debounce?.cancel();
              _debounce = Timer(const Duration(milliseconds: 1200), _pullMine);
            },
          )
          .subscribe();
    } catch (_) {}
  }

  /// The driver's own running jobs, fetched on their own (a few rows, not the whole organisation).
  /// A job that was not on this phone yet is announced.
  Future<void> _pullMine({bool announce = true}) async {
    if (_pulling) return;
    final user = ref.read(authControllerProvider).valueOrNull;
    if (user == null) return;
    _pulling = true;
    try {
      final fresh =
          await ref.read(supabasePullServiceProvider).pullMyDeliveries(user.id);
      if (announce && _firstPullDone && fresh.isNotEmpty && mounted) {
        HapticFeedback.mediumImpact();
        _showNewJob();
      }
      _firstPullDone = true;
    } catch (_) {
      // Offline: the next try catches up.
    } finally {
      _pulling = false;
    }
  }

  /// Phone unlocked / app brought back to the foreground: pull the org so a
  /// job assigned while we were in the background appears without a manual
  /// swipe-to-refresh. The Drift stream repaints the list when rows land.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _pullOnResume();
  }

  void _pullOnResume() {
    final now = DateTime.now();
    if (_lastResumePull != null &&
        now.difference(_lastResumePull!) < const Duration(seconds: 5)) {
      return;
    }
    _lastResumePull = now;
    _pullMine(); // the driver's jobs first: quick
    final orgId = ref.read(authControllerProvider).valueOrNull?.organizationId;
    if (orgId == null || orgId.isEmpty) return;
    ref.read(supabasePullServiceProvider).pullOrgData(orgId).catchError((_) {});
  }

  Future<_DriverHomeData> _load() async {
    final user = ref.read(authControllerProvider).valueOrNull;
    if (user != null) {
      // Keep the scan-to-start switch and the vehicle QR list on the phone (never waits, never fails).
      VehicleScan.refresh(
          ref.read(appDatabaseProvider), user.organizationId ?? '');
      DuaSafar.refresh(ref.read(appDatabaseProvider), user.organizationId);
    }
    if (user == null) {
      return const _DriverHomeData(
          assigned: [], inProgress: null, recentCompleted: []);
    }
    final repo = ref.read(deliveryRepositoryProvider);
    final assigned = await repo.list(
      statuses: {DeliveryStatus.assigned},
      driverId: user.id,
    );
    final active = await repo.activeForDriver(user.id);
    final now = DateTime.now();
    final fromDate = DateTime(now.year, now.month, now.day)
        .subtract(const Duration(days: 6));
    final completed = await repo.list(
      statuses: {DeliveryStatus.completed, DeliveryStatus.cancelled},
      driverId: user.id,
      from: fromDate,
    );
    return _DriverHomeData(
      assigned: assigned,
      inProgress: active,
      recentCompleted: completed,
    );
  }

  /// A new job arrived while this screen is open: a full blue screen with the truck for about 1.5
  /// seconds (a tap closes it). Only when this screen is the one in front; the vibration is kept.
  void _showNewJob() {
    if (!(ModalRoute.of(context)?.isCurrent ?? false)) return;
    Navigator.of(context).push(
      savedRoute<void>(
        context,
        const FlashScreen(
            bg: DC.blue,
            icon: Icons.local_shipping,
            wordKey: 'newjobin',
            ms: 1500),
      ),
    );
  }

  /// Starts a free route, or opens the one already running. A progress circle shows at once (the
  /// start waits a few seconds at most for GPS, and used to look as if nothing was happening).
  Future<void> _openFreeRoute() async {
    final messenger = ScaffoldMessenger.of(context);
    void say(String m) => messenger.showSnackBar(SnackBar(content: Text(m)));
    // Scan-to-start (company setting): a new free route starts only after the vehicle QR is scanned.
    // A free route that is already running just opens.
    final me = ref.read(authControllerProvider).valueOrNull;
    if (me != null &&
        await VehicleScan.required(
            ref.read(appDatabaseProvider), me.organizationId)) {
      final running = await ref
          .read(deliveryRepositoryProvider)
          .list(statuses: {DeliveryStatus.inProgress}, driverId: me.id);
      if (!running.any((r) => r.isFreeRoute)) {
        if (!mounted) return;
        final v = await scanVehicleForStart(context, ref);
        if (v == null || !mounted) return;
      }
    }
    final nav = Navigator.of(context, rootNavigator: true);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const PopScope(
          canPop: false, child: Center(child: CircularProgressIndicator())),
    );
    void closeProgress() {
      if (nav.canPop()) nav.pop();
    }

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
      if (await DuaSafar.enabled(
          ref.read(appDatabaseProvider), user.organizationId)) {
        DuaSafar.play();
      } else {
        ref.read(soundControllerProvider.notifier).play(AppSound.routeStart);
      }
      closeProgress();
      if (!mounted) return;
      context.push('/driver/free-route/${d.id}');
    } on StateError catch (e) {
      closeProgress();
      say(e.message);
    } catch (_) {
      closeProgress();
      say('Could not start a free route. Please try again.');
    }
  }

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    final user = ref.watch(authControllerProvider).valueOrNull;
    final firstName = user?.name.split(' ').first ?? 'Driver';
    ref.watch(driverFontProvider); // the bundled Urdu font
    ref.watch(driverLangProvider);

    return DriverScope(
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Scaffold(
          backgroundColor: DC.bg,
          body: SafeArea(
            bottom: false,
            child: Column(
              children: [
                _TopBar(
                  firstName: firstName,
                  onSettings: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                        builder: (_) => const DriverSettingsPage()),
                  ),
                ),
                Expanded(
                  child: StreamBuilder<_DriverHomeData>(
                    stream: ref.watch(driverHomeStreamProvider.stream),
                    builder: (context, snap) {
                      if (snap.connectionState == ConnectionState.waiting) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      final data = snap.data ??
                          const _DriverHomeData(
                              assigned: [],
                              inProgress: null,
                              recentCompleted: []);
                      return RefreshIndicator(
                        // Pull-to-refresh triggers an actual Supabase fetch (as before): the driver's own jobs
                        // first, the rest of the organisation's data afterwards in the background.
                        onRefresh: () async {
                          await _pullMine(announce: false);
                          final orgId = ref
                              .read(authControllerProvider)
                              .valueOrNull
                              ?.organizationId;
                          if (orgId != null && orgId.isNotEmpty) {
                            ref
                                .read(supabasePullServiceProvider)
                                .pullOrgData(orgId)
                                .catchError((_) {});
                          }
                          if (mounted) setState(() {});
                        },
                        child: ListView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                          children: [
                            const _Notices(),
                            ..._jobArea(data),
                            const SizedBox(height: 10),
                            const _IssueRow(),
                            if (data.recentCompleted.isNotEmpty) ...[
                              const SizedBox(height: 22),
                              Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: Bi.w('last7',
                                    color: DC.ink, urSize: 20, enSize: 12),
                              ),
                              for (final d in data.recentCompleted)
                                _HistoryRow(
                                  delivery: d,
                                  onTap: () =>
                                      context.push('/driver/delivery/${d.id}'),
                                ),
                            ],
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          bottomNavigationBar: _HomeBar(
            onFreeRoute: _openFreeRoute,
            onHistory: () => context.push('/driver/history'),
            onReports: () => context.push('/driver/reports'),
          ),
        ),
      ),
    );
  }

  /// The job card: a new job (the first assigned one, large; the others as rows), the running job
  /// (blue card; the others locked), or a card saying there is no job.
  List<Widget> _jobArea(_DriverHomeData data) {
    final running = data.inProgress;
    if (running != null) {
      return [
        _RunningCard(delivery: running, onContinue: () => _openActive(running)),
        for (final d in data.assigned)
          _OtherJobRow(
              delivery: d,
              locked: true,
              onTap: () => _openAssigned(d, blocked: true)),
      ];
    }
    if (data.assigned.isEmpty) return const [_NoJobCard()];
    final first = data.assigned.first;
    final rest = data.assigned.skip(1).toList();
    return [
      _NewJobCard(
          delivery: first, onOpen: () => _openAssigned(first, blocked: false)),
      if (rest.isNotEmpty) ...[
        const SizedBox(height: 16),
        Bi.w('nextjob', color: DC.ink, urSize: 18, enSize: 11),
        for (final d in rest)
          _OtherJobRow(
              delivery: d,
              locked: false,
              onTap: () => _openAssigned(d, blocked: false)),
      ],
    ];
  }

  Future<void> _openActive(Delivery d) async {
    if (d.isFreeRoute) {
      await context.push<bool>('/driver/free-route/${d.id}');
      return;
    }
    final changed = await context.push<bool>('/driver/delivery/${d.id}');
    if (changed == true && mounted) setState(() {});
  }

  Future<void> _openAssigned(Delivery d, {required bool blocked}) async {
    if (blocked) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content:
                Text('${urWord('finishfirst')} / ${enWord('finishfirst')}')),
      );
      return;
    }
    final changed = await context.push<bool>('/driver/delivery/${d.id}');
    if (changed == true && mounted) setState(() {});
  }
}

class _DriverHomeData {
  final List<Delivery> assigned;
  final Delivery? inProgress;
  final List<Delivery> recentCompleted;

  const _DriverHomeData({
    required this.assigned,
    required this.inProgress,
    required this.recentCompleted,
  });
}
