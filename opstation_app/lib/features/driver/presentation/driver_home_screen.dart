import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:geolocator/geolocator.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/database/app_database.dart';
import '../../../core/database/app_database_provider.dart';
import '../../../core/theme/app_colors.dart';
import '../../../shared/widgets/role_home_scaffold.dart';
import '../../../shared/widgets/quick_actions_menu.dart';
import '../../../core/services/sound_controller.dart';
import '../../../core/services/device_gps_service.dart';
import '../../../shared/widgets/temp_password_banner.dart';
import '../../../shared/widgets/update_app_banner.dart';
import '../../../core/supabase/supabase_pull_service.dart';
import '../../auth/models/user_role.dart';
import '../../auth/providers/auth_controller.dart';
import '../../dispatch/data/delivery_repository.dart';
import '../../dispatch/models/delivery.dart';
import '../services/vehicle_scan_service.dart';
import '../services/dua_safar.dart';
import 'vehicle_scan_flow.dart';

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
    final proceed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        title: const Text('Enable location'),
        content: const Text(
          'Opstation uses your location to verify deliveries at each '
          'stop. Allowing now means no interruptions mid-delivery.\n\n'
          'Your location is captured only when you mark a stop as '
          'delivered or failed \u2014 not continuously in the background.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Maybe later'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Allow'),
          ),
        ],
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
            filter: PostgresChangeFilter(type: PostgresChangeFilterType.eq, column: 'driver_id', value: uid),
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
      final fresh = await ref.read(supabasePullServiceProvider).pullMyDeliveries(user.id);
      if (announce && _firstPullDone && fresh.isNotEmpty && mounted) {
        HapticFeedback.mediumImpact();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(fresh.length == 1 ? 'New job assigned to you' : '${fresh.length} new jobs assigned to you')),
        );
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
    final orgId =
        ref.read(authControllerProvider).valueOrNull?.organizationId;
    if (orgId == null || orgId.isEmpty) return;
    ref.read(supabasePullServiceProvider).pullOrgData(orgId).catchError((_) {});
  }

  Future<_DriverHomeData> _load() async {
    final user = ref.read(authControllerProvider).valueOrNull;
    if (user != null) {
      // Keep the scan-to-start switch and the vehicle QR list on the phone (never waits, never fails).
      VehicleScan.refresh(ref.read(appDatabaseProvider), user.organizationId ?? '');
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

  /// Quick Actions: Free route. The driver marks the places he goes to (each with a picture) and ends
  /// the route when done; it is a job of his own, so its summary is his driver report.
  Future<void> _showQuickActions() async {
    final picked = await showQuickActionsMenu(context, const [
      QuickActionItem(
        id: 'free',
        label: 'Free route',
        hint: 'Mark places as you go',
        icon: Icons.add_road,
        bg: AppColors.warningLight,
        fg: AppColors.warningDark,
      ),
    ]);
    if (!mounted || picked != 'free') return;
    await _openFreeRoute();
  }

  /// Starts a free route, or opens the one already running. A progress circle shows at once (the
  /// start waits a few seconds at most for GPS, and used to look as if nothing was happening).
  Future<void> _openFreeRoute() async {
    final messenger = ScaffoldMessenger.of(context);
    void say(String m) => messenger.showSnackBar(SnackBar(content: Text(m)));
    // Scan-to-start (company setting): a new free route starts only after the vehicle QR is scanned.
    // A free route that is already running just opens.
    final me = ref.read(authControllerProvider).valueOrNull;
    if (me != null && await VehicleScan.required(ref.read(appDatabaseProvider), me.organizationId)) {
      final running = await ref.read(deliveryRepositoryProvider).list(statuses: {DeliveryStatus.inProgress}, driverId: me.id);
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
      builder: (_) => const PopScope(canPop: false, child: Center(child: CircularProgressIndicator())),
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
      if (await DuaSafar.enabled(ref.read(appDatabaseProvider), user.organizationId)) {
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
    final user = ref.watch(authControllerProvider).valueOrNull;
    final firstName = user?.name.split(' ').first ?? 'Driver';
    final dateStr = DateFormat('EEEE, d MMMM y').format(DateTime.now());

    return RoleHomeScaffold(
      appBarTitle: 'Home',
      floatingActionButton: QuickActionsButton(onPressed: _showQuickActions),
      body: StreamBuilder<_DriverHomeData>(
        stream: ref.watch(driverHomeStreamProvider.stream),
        builder: (context, snap) {
          if (snap.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          final data = snap.data ??
              const _DriverHomeData(
                  assigned: [], inProgress: null, recentCompleted: []);
          return RefreshIndicator(
            // Pull-to-refresh now triggers an actual Supabase fetch so
            // newly-assigned deliveries (e.g. created from the web admin)
            // appear without forcing the driver to log out and back in.
            // Local DB rebuild after the pull picks up the new rows.
            onRefresh: () async {
              // The driver's own jobs first (quick), the rest of the organisation's data afterwards
              // in the background, so the swipe no longer waits for everything.
              await _pullMine(announce: false);
              final orgId = ref.read(authControllerProvider).valueOrNull?.organizationId;
              if (orgId != null && orgId.isNotEmpty) {
                ref.read(supabasePullServiceProvider).pullOrgData(orgId).catchError((_) {});
              }
              if (mounted) setState(() {});
            },
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
              children: [
                const SizedBox(height: 8),
                Text(
                  'Hi, $firstName',
                  style: const TextStyle(
                      fontSize: 28, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Text(
                  dateStr,
                  style: TextStyle(
                    color: Theme.of(context)
                        .textTheme
                        .bodyMedium
                        ?.color
                        ?.withOpacity(0.65),
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 24),
                const TempPasswordBanner(),
                const UpdateAppBanner(padding: EdgeInsets.only(top: 8)),
                if (data.inProgress != null) ...[
                  const _SectionTitle(
                      'IN PROGRESS', AppColors.warningDark),
                  const SizedBox(height: 8),
                  _ActiveDeliveryCard(
                    delivery: data.inProgress!,
                    onTap: () => _openActive(data.inProgress!),
                  ),
                  const SizedBox(height: 20),
                ],
                _SectionTitle(
                  data.inProgress == null
                      ? 'ASSIGNED TO YOU'
                      : 'QUEUED (COMPLETE ACTIVE FIRST)',
                  AppColors.textSecondaryLight,
                ),
                const SizedBox(height: 8),
                if (data.assigned.isEmpty)
                  _EmptyCard(
                    icon: Icons.local_shipping_outlined,
                    title: data.inProgress == null
                        ? 'No assigned jobs'
                        : 'Nothing queued',
                    subtitle: data.inProgress == null
                        ? 'Your dispatch manager will assign deliveries and pickups here.'
                        : 'Complete the active job; more will appear here as they\'re assigned.',
                  )
                else
                  for (final d in data.assigned)
                    _AssignedDeliveryCard(
                      delivery: d,
                      blocked: data.inProgress != null,
                      onTap: () =>
                          _openAssigned(d, blocked: data.inProgress != null),
                    ),
                if (data.recentCompleted.isNotEmpty) ...[
                  const SizedBox(height: 20),
                  Row(
                    children: [
                      const _SectionTitle('RECENT (LAST 7 DAYS)',
                          AppColors.textSecondaryLight),
                      const Spacer(),
                      TextButton.icon(
                        onPressed: () =>
                            context.push('/driver/reports'),
                        icon: const Icon(Icons.picture_as_pdf_outlined, size: 14),
                        label: const Text('Reports'),
                        style: TextButton.styleFrom(
                          padding:
                              const EdgeInsets.symmetric(horizontal: 8),
                          minimumSize: const Size(0, 28),
                          tapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                        ),
                      ),
                      TextButton.icon(
                        onPressed: () =>
                            context.push('/driver/history'),
                        icon: const Icon(Icons.history, size: 14),
                        label: const Text('History'),
                        style: TextButton.styleFrom(
                          padding:
                              const EdgeInsets.symmetric(horizontal: 8),
                          minimumSize: const Size(0, 28),
                          tapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  for (final d in data.recentCompleted)
                    _CompletedDeliveryCard(delivery: d),
                ] else ...[
                  // Even when the 7-day window is empty, the driver
                  // might have older history worth opening.
                  const SizedBox(height: 20),
                  OutlinedButton.icon(
                    onPressed: () => context.push('/driver/history'),
                    icon: const Icon(Icons.history, size: 16),
                    label: const Text('View all past deliveries'),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(double.infinity, 42),
                    ),
                  ),
                  const SizedBox(height: 10),
                  OutlinedButton.icon(
                    onPressed: () => context.push('/driver/reports'),
                    icon: const Icon(Icons.picture_as_pdf_outlined, size: 16),
                    label: const Text('Delivery reports & PDF export'),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(double.infinity, 42),
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _openActive(Delivery d) async {
    if (d.isFreeRoute) {
      await context.push<bool>('/driver/free-route/${d.id}');
      return;
    }
    final changed =
        await context.push<bool>('/driver/delivery/${d.id}');
    if (changed == true && mounted) setState(() {});
  }

  Future<void> _openAssigned(Delivery d, {required bool blocked}) async {
    if (blocked) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
              'Complete the active delivery before starting another.'),
        ),
      );
      return;
    }
    final changed =
        await context.push<bool>('/driver/delivery/${d.id}');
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

class _SectionTitle extends StatelessWidget {
  final String text;
  final Color color;
  const _SectionTitle(this.text, this.color);

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 11,
        fontWeight: FontWeight.w700,
        letterSpacing: 1.0,
        color: color,
      ),
    );
  }
}

class _EmptyCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  const _EmptyCard({
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: [
            Container(
              width: 56,
              height: 56,
              decoration: BoxDecoration(
                color: AppColors.warningLight,
                borderRadius: BorderRadius.circular(14),
              ),
              alignment: Alignment.center,
              child: Icon(icon,
                  color: AppColors.warningDark, size: 28),
            ),
            const SizedBox(height: 12),
            Text(title,
                style: const TextStyle(
                    fontWeight: FontWeight.w700, fontSize: 15)),
            const SizedBox(height: 4),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context)
                        .textTheme
                        .bodyMedium
                        ?.color
                        ?.withOpacity(0.65),
                  ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ActiveDeliveryCard extends StatelessWidget {
  final Delivery delivery;
  final VoidCallback onTap;
  const _ActiveDeliveryCard({required this.delivery, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final progress = delivery.stops.isEmpty
        ? 0.0
        : (delivery.deliveredCount + delivery.failedCount) /
            delivery.stops.length;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [AppColors.warningDark, AppColors.warning],
          ),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.local_shipping,
                    color: Colors.white, size: 22),
                const SizedBox(width: 8),
                Text(
                  'Tap to resume · ${delivery.composition}',
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
                const Spacer(),
                const Icon(Icons.chevron_right, color: Colors.white),
              ],
            ),
            const SizedBox(height: 12),
            if (delivery.isFreeRoute)
              Row(
                children: [
                  Expanded(child: _stat('${delivery.stops.length}', 'VISITS')),
                  Expanded(
                    child: _stat(
                      delivery.startedAt == null ? '-' : DateFormat('hh:mm a').format(delivery.startedAt!),
                      'STARTED',
                    ),
                  ),
                ],
              )
            else
              Row(
                children: [
                  Expanded(
                    child: _stat('${delivery.stops.length}', 'STOPS'),
                  ),
                  Expanded(
                    child: _stat(
                      '${delivery.deliveredCount}/${delivery.stops.length}',
                      'DONE',
                    ),
                  ),
                  Expanded(
                    child: delivery.hasDeliveries
                        ? _stat('Rs ${delivery.cashCollected}', 'COLLECTED')
                        : _stat('${delivery.pickupCount}', 'PICKUPS'),
                  ),
                ],
              ),
            const SizedBox(height: 12),
            if (!delivery.isFreeRoute)
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: progress,
                backgroundColor: Colors.white.withOpacity(0.3),
                color: Colors.white,
                minHeight: 6,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _stat(String value, String label) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          value,
          style: const TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w800,
            color: Colors.white,
          ),
        ),
        Text(
          label,
          style: const TextStyle(
            fontSize: 9,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.8,
            color: Colors.white,
          ),
        ),
      ],
    );
  }
}

class _AssignedDeliveryCard extends StatelessWidget {
  final Delivery delivery;
  final bool blocked;
  final VoidCallback onTap;
  const _AssignedDeliveryCard({
    required this.delivery,
    required this.blocked,
    required this.onTap,
  });

  Widget _tag(String text, Color color) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(
          color: color.withOpacity(0.14),
          borderRadius: BorderRadius.circular(4),
        ),
        child: Text(text,
            style: TextStyle(
                fontSize: 9,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.4,
                color: color)),
      );

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.borderLight),
      ),
      child: Opacity(
        opacity: blocked ? 0.6 : 1.0,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: AppColors.primaryLight,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    '${delivery.stops.length}',
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w800,
                      color: AppColors.primary,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        delivery.hasDeliveries
                            ? '${delivery.composition} · Rs ${delivery.cashAmount} to collect'
                            : delivery.composition,
                        style: const TextStyle(
                            fontSize: 14, fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 3),
                      // Composition tags: blue = deliveries, amber = pickups.
                      Wrap(spacing: 4, children: [
                        if (delivery.deliveryCount > 0)
                          _tag('${delivery.deliveryCount} DEL', AppColors.primary),
                        if (delivery.pickupCount > 0)
                          _tag('${delivery.pickupCount} PICK', AppColors.warningDark),
                      ]),
                      const SizedBox(height: 2),
                      Text(
                        'Assigned ${DateFormat('d MMM · HH:mm').format(delivery.createdAt)}',
                        style: const TextStyle(
                          fontSize: 11,
                          color: AppColors.textSecondaryLight,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  blocked ? Icons.lock_outline : Icons.chevron_right,
                  size: 20,
                  color: blocked
                      ? AppColors.textTertiaryLight
                      : AppColors.textSecondaryLight,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CompletedDeliveryCard extends StatefulWidget {
  final Delivery delivery;
  const _CompletedDeliveryCard({required this.delivery});

  @override
  State<_CompletedDeliveryCard> createState() =>
      _CompletedDeliveryCardState();
}

class _CompletedDeliveryCardState extends State<_CompletedDeliveryCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final delivery = widget.delivery;
    final when = delivery.completedAt ?? delivery.createdAt;
    final isCancelled = delivery.status == DeliveryStatus.cancelled;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.borderLight),
      ),
      child: Column(
        children: [
          InkWell(
            onTap: () => setState(() => _expanded = !_expanded),
            borderRadius: BorderRadius.circular(10),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  Icon(
                    isCancelled
                        ? Icons.cancel_outlined
                        : Icons.check_circle_outline,
                    size: 20,
                    color: isCancelled
                        ? AppColors.danger
                        : AppColors.success,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isCancelled
                              ? 'Cancelled · ${delivery.stops.length} stops'
                              : '${delivery.deliveredCount}/${delivery.stops.length} delivered · Rs ${delivery.cashCollected} collected',
                          style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600),
                        ),
                        Text(
                          DateFormat('d MMM · HH:mm').format(when),
                          style: const TextStyle(
                            fontSize: 11,
                            color: AppColors.textSecondaryLight,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Icon(
                    _expanded
                        ? Icons.keyboard_arrow_up
                        : Icons.keyboard_arrow_down,
                    size: 20,
                    color: AppColors.textSecondaryLight,
                  ),
                ],
              ),
            ),
          ),
          if (_expanded) _expandedDetails(delivery, isCancelled),
        ],
      ),
    );
  }

  Widget _expandedDetails(Delivery delivery, bool isCancelled) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Divider(height: 16),
          if (!isCancelled) ...[
            // Counts bar: small inline summary of outcomes.
            Row(
              children: [
                _miniStat(Icons.check, 'Delivered',
                    '${delivery.deliveredCount}', AppColors.success),
                const SizedBox(width: 12),
                _miniStat(Icons.close, 'Failed',
                    '${delivery.failedCount}', AppColors.danger),
                if (delivery.outsideGeofenceCount > 0) ...[
                  const SizedBox(width: 12),
                  _miniStat(Icons.location_searching, 'Outside',
                      '${delivery.outsideGeofenceCount}',
                      AppColors.warningDark),
                ],
              ],
            ),
            const SizedBox(height: 10),
          ],
          // Stop-by-stop summary. Kept compact — one line per stop, no
          // photos / full addresses. Tap "Open delivery" to see the
          // full detail view.
          for (final stop in delivery.stops)
            _stopLine(stop, isCancelled: isCancelled),
          const SizedBox(height: 8),
          TextButton.icon(
            onPressed: () {
              GoRouter.of(context)
                  .push('/driver/delivery/${delivery.id}');
            },
            icon: const Icon(Icons.open_in_new, size: 14),
            label: const Text('Open delivery'),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 0),
              minimumSize: const Size(0, 32),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
        ],
      ),
    );
  }

  Widget _miniStat(
      IconData icon, String label, String value, Color color) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 13, color: color),
        const SizedBox(width: 3),
        Text(value,
            style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: color)),
        const SizedBox(width: 3),
        Text(label,
            style: const TextStyle(
              fontSize: 11,
              color: AppColors.textSecondaryLight,
            )),
      ],
    );
  }

  Widget _stopLine(DeliveryStop stop, {required bool isCancelled}) {
    IconData icon;
    Color color;
    switch (stop.status) {
      case DeliveryStopStatus.delivered:
        icon = Icons.check_circle;
        color = AppColors.success;
        break;
      case DeliveryStopStatus.failed:
        icon = Icons.cancel;
        color = AppColors.danger;
        break;
      case DeliveryStopStatus.pending:
        icon = Icons.remove_circle_outline;
        color = AppColors.textTertiaryLight;
        break;
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              stop.customerName,
              style: const TextStyle(fontSize: 12),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (!isCancelled &&
              stop.status == DeliveryStopStatus.delivered &&
              stop.paymentType == PaymentType.cash &&
              stop.cashReceived != null)
            Text(
              'Rs ${stop.cashReceived}',
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          if (stop.status == DeliveryStopStatus.failed &&
              stop.failureReason != null) ...[
            Flexible(
              child: Text(
                stop.failureReason!,
                style: const TextStyle(
                  fontSize: 11,
                  color: AppColors.danger,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.right,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
