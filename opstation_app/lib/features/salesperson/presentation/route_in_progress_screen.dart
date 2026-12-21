import 'dart:async';

import 'package:flutter/material.dart';
import '../../../core/utils/location_check.dart' show suspectLocationIdsProvider, locFixWarningProvider, LocFixWarning, BiText;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../orders/presentation/order_create_modal.dart';
import '../../orders/data/field_order_repository.dart';
import '../../auth/providers/auth_controller.dart';
import '../../customers/services/field_location_capture.dart';

import '../../../core/theme/app_colors.dart';
import '../../../core/services/sound_controller.dart';
import '../../../core/services/device_gps_service.dart';
import '../../../core/database/app_database_provider.dart';
import '../../../core/utils/free_visits.dart';
import '../../../core/utils/geo_utils.dart';
import '../../../shared/widgets/status_badge.dart';
import '../models/customer.dart';
import '../models/trip.dart';
import '../providers/trip_controller.dart';
import '../data/salesperson_repository.dart';
import '../../reports/presentation/export_pdf_sheet.dart';
import 'dialogs/mark_visit_dialog.dart';
import 'dialogs/skip_visit_dialog.dart';
import 'widgets/status_count_cell.dart';
import 'widgets/free_visit_buttons.dart';
import 'widgets/empty_route_notice.dart';
import 'widgets/free_visits_list.dart';
import '../services/free_visit_photo_service.dart';
import 'widgets/route_guide_widgets.dart';
import 'widgets/npl_widgets.dart';
import '../services/route_guide.dart';

/// The in-progress route screen: counters at top, filterable stop list,
/// "Slide to complete" at the bottom. When the trip is closed, switches
/// to the completion view with Start Again / Export Report.
class RouteInProgressScreen extends ConsumerStatefulWidget {
  const RouteInProgressScreen({super.key});

  @override
  ConsumerState<RouteInProgressScreen> createState() =>
      _RouteInProgressScreenState();
}

class _RouteInProgressScreenState extends ConsumerState<RouteInProgressScreen> {
  final _searchCtrl = TextEditingController();

  @override
  void dispose() {
    _freeTimer?.cancel();
    _searchCtrl.dispose();
    try { _guide.stop(); } catch (_) {}
    super.dispose();
  }

  late final RouteGuideController _guide = ref.read(routeGuideProvider.notifier);

  bool _healing = false;

  @override
  void initState() {
    super.initState();
    _guide; // keep a handle so the guide can be stopped when leaving
    // A trip keeps the customers its route had when it started. If the phone did not have them all
    // then, they are brought in now (nothing is fetched when all are here).
    WidgetsBinding.instance.addPostFrameCallback((_) => _healCustomers());
    _freeTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (mounted) setState(() => _freeTick++);
    });
  }

  /// Brings in the route's customers that this trip is missing; [refresh] asks the server first.
  Future<void> _healCustomers({bool refresh = false}) async {
    if (_healing) return;
    setState(() => _healing = true);
    try {
      final r = await ref.read(tripControllerProvider.notifier).healActiveTripStops(refresh: refresh);
      if (!mounted) return;
      String? msg;
      if (r.added > 0) {
        msg = '${r.added} customer${r.added == 1 ? '' : 's'} added to this route';
      } else if (r.stillMissing > 0) {
        msg = '${r.stillMissing} customer${r.stillMissing == 1 ? '' : 's'} of this route could not be loaded. '
            'Check your internet connection, or tell your manager (they may not be available to your account).';
      } else if (refresh) {
        msg = 'Customers are up to date';
      }
      if (msg != null) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 5)));
      }
    } catch (_) {
      if (refresh && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not refresh. Check your internet connection and try again.')));
      }
    } finally {
      if (mounted) setState(() => _healing = false);
    }
  }

  List<Customer> _filter(Trip trip) {
    final stops = trip.stopSnapshot;
    final q = _searchCtrl.text.trim().toLowerCase();
    final searched = q.isEmpty
        ? stops
        : stops.where((c) {
            return c.shopName.toLowerCase().contains(q) ||
                c.address.toLowerCase().contains(q) ||
                c.code.toLowerCase().contains(q) ||
                c.phone.toLowerCase().contains(q);
          }).toList();

    // Reorder: pending stops stay at the top (in their original order),
    // touched stops (verified / outside / noLocation / skipped) drop to
    // the bottom. Preserves the routing sequence for whatever's still
    // to do while surfacing it prominently.
    final byCustomer = trip.statusByCustomer;
    final pending = <Customer>[];
    final done = <Customer>[];
    for (final c in searched) {
      final status = byCustomer[c.id] ?? VisitStatus.pending;
      if (status == VisitStatus.pending) {
        pending.add(c);
      } else {
        done.add(c);
      }
    }
    return [...pending, ...done];
  }

  Future<void> _openMarkVisit(Customer customer) async {
    // A stop that already has a payment gets "Add payment": the same form,
    // saved as another payment line on this running route.
    final paid = (ref.read(tripControllerProvider).valueOrNull?.active?.visits ?? const <Visit>[])
        .any((v) => v.customerId == customer.id && v.amount > 0);
    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).cardColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => MarkVisitDialog(customer: customer, addPayment: paid),
    );
    if (ok == true && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(paid ? 'Payment added' : 'Visit marked'),
          behavior: SnackBarBehavior.floating,
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _openSkip(Customer customer) async {
    await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).cardColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => SkipVisitDialog(customer: customer),
    );
  }

  bool _freeBusy = false;
  String _freeStep = ''; // what Mark visit is doing now
  Timer? _freeTimer; // refreshes the list so a visit shows when it has been sent
  int _freeTick = 0; // bumps to refresh the "visits without a customer" count

  /// Free route: mark a visit right here, without choosing a customer. The
  /// phone's GPS point is the visit; the place name follows a moment later.
  Future<void> _markFreeVisit() async {
    if (_freeBusy) return;
    setState(() {
      _freeBusy = true;
      _freeStep = 'Getting your location...';
    });
    final messenger = ScaffoldMessenger.of(context);
    void say(String m) => messenger.showSnackBar(SnackBar(content: Text(m)));
    try {
      final gate = await ref.read(deviceGpsServiceProvider).getFixMandatory();
      if (!mounted) return;
      if (gate.outcome == GpsOutcome.serviceDisabled) {
        say('Turn on your device location (GPS) to mark a visit, then try again.');
        return;
      }
      if (gate.outcome == GpsOutcome.permissionBlocked) {
        say('Location permission is blocked. Enable it for Opstation in your phone Settings, then try again.');
        return;
      }
      if (gate.outcome == GpsOutcome.permissionDenied) {
        say('Location permission is required to mark a visit. Please allow it and try again.');
        return;
      }
      final fix = gate.fix;
      if (fix == null) {
        say('GPS is not responding, so the visit was not saved. Step outside or near a window for a few seconds, then try again.');
        return;
      }
      // The camera opens first; the picture is stamped with this visit's own GPS point. Closing
      // the camera without a picture marks nothing; a camera that cannot be opened still marks the
      // visit (without a picture).
      setState(() => _freeStep = 'Opening the camera...');
      final shot = await ref.read(freeVisitPhotoServiceProvider).shoot(lat: fix.lat, lng: fix.lng);
      if (!mounted) return;
      if (shot.result == FreeVisitShotResult.cancelled) {
        say('Visit not marked. Take the picture to mark the visit.');
        return;
      }
      setState(() => _freeStep = 'Saving the visit...');
      final photoPath = shot.path;
      final n = await ref.read(tripControllerProvider.notifier).markFreeVisit(
            lat: fix.lat,
            lng: fix.lng,
            accuracyMeters: fix.accuracy,
            photoPath: photoPath,
          );
      ref.read(soundControllerProvider.notifier).play(AppSound.visitMarked);
      say(photoPath == null ? 'Visit $n marked (the camera could not be opened, so no picture)' : 'Visit $n marked with a photo ✓');
      if (mounted) setState(() => _freeTick++);
    } catch (e) {
      final m = '$e'.replaceFirst('Bad state: ', '').replaceFirst('Invalid argument(s): ', '');
      if (mounted) say('Could not mark the visit: $m');
    } finally {
      if (mounted) setState(() => _freeBusy = false);
    }
  }

  /// Free route: pick an existing customer (excluding ones already added), add
  /// them as a stop, then open the normal visit modal immediately.
  Future<void> _addFreeCustomer(Trip trip) async {
    final existingIds = trip.stopSnapshot.map((c) => c.id).toSet();
    final picked = await showModalBottomSheet<Customer>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).cardColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => _FreeCustomerPickerSheet(excludeIds: existingIds),
    );
    if (picked == null || !mounted) return;
    try {
      await ref.read(tripControllerProvider.notifier).addFreeStop(picked);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not add customer: $e')),
      );
      return;
    }
    if (!mounted) return;
    await _openMarkVisit(picked);
  }

  /// Ask before ending a route that looks unfinished, so a mistaken slide
  /// doesn't close it (and a restart doesn't split the day into two trips).
  ///  • No visits at all  → strong warning, "Keep going" is the main button.
  ///  • Some stops still pending → lighter reminder with the count.
  Future<bool> _confirmEnd() async {
    final trip = ref.read(tripControllerProvider).valueOrNull?.active;
    if (trip == null) return true;
    final visited = trip.visitedCount;
    final skipped = trip.skippedCount;
    final pending = trip.pendingCount;
    final total = trip.stopSnapshot.length;
    final freeMarked = await FreeVisits.countForTrip(ref.read(appDatabaseProvider), trip.id);
    final noActivity = visited == 0 && skipped == 0 && freeMarked == 0;
    if (!noActivity && pending == 0) return true; // finished — no prompt

    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        icon: Icon(
          noActivity ? Icons.warning_amber_rounded : Icons.flag_outlined,
          color: noActivity ? const Color(0xFFD97706) : const Color(0xFF2563EB),
          size: 36,
        ),
        title: Text(noActivity ? 'End route with no visits?' : 'End route now?'),
        content: Text(
          noActivity
              ? "You haven't visited anyone on this route yet"
                  "${total > 0 ? ' (0 of $total)' : ''}.\n\n"
                  'If you end it now it will show as an abandoned trip. '
                  'If you slid this by mistake, tap Keep going.'
              : '$pending of $total stop${total == 1 ? '' : 's'} '
                  '${pending == 1 ? 'is' : 'are'} still pending.\n\n'
                  'End the route anyway?',
          style: const TextStyle(fontSize: 14.5, height: 1.4),
        ),
        actionsAlignment: MainAxisAlignment.spaceBetween,
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: TextButton.styleFrom(
                foregroundColor: noActivity ? const Color(0xFFDC2626) : null),
            child: const Text('End route'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Keep going'),
          ),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _completeTrip() async {
    if (!await _confirmEnd()) return;
    if (!mounted) return;
    // Same gate as marking a visit: a route can't be closed with location
    // switched off or permission denied, otherwise the end-of-route position
    // is unverifiable and the geofencing rules are trivially bypassed. A weak
    // signal (permission granted, location on, no fix yet) is allowed through
    // so a rep inside a building isn't stranded mid-route.
    final gate = await ref.read(deviceGpsServiceProvider)
        .getFixResult(timeout: const Duration(seconds: 8));
    if (!mounted) return;
    String? blockReason;
    switch (gate.outcome) {
      case GpsOutcome.serviceDisabled:
        blockReason =
            'Turn on your device location (GPS) to complete the route.';
        break;
      case GpsOutcome.permissionBlocked:
        blockReason =
            'Location permission is blocked. Enable it for Opstation in your phone Settings, then try again.';
        break;
      case GpsOutcome.permissionDenied:
        blockReason =
            'Location permission is required to complete the route.';
        break;
      default:
        blockReason = null;
    }
    if (blockReason != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(blockReason),
          behavior: SnackBarBehavior.floating,
          backgroundColor: const Color(0xFFDC2626),
          duration: const Duration(seconds: 5),
        ),
      );
      return;
    }

    await ref.read(tripControllerProvider.notifier).completeTrip();
    ref.read(soundControllerProvider.notifier).play(AppSound.routeEnd);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Route completed!'),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _showExport(Trip trip) async {
    await showExportPdfSheet(context, trip: trip);
  }

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(tripControllerProvider);

    return async.when(
      loading: () => const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      ),
      error: (e, _) => Scaffold(
        appBar: AppBar(leading: const BackButton()),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text('Failed to load trip: $e'),
          ),
        ),
      ),
      data: (state) => _buildForState(context, state),
    );
  }

  Widget _buildForState(BuildContext context, TripState state) {
    // The screen shows either the active trip OR the most recent completed
    // trip (so the user can still see completion + export after closing).
    final trip = state.active ??
        (state.completedToday.isNotEmpty ? state.completedToday.last : null);

    if (trip == null) {
      return Scaffold(
        appBar: AppBar(
          leading: const BackButton(),
          title: const Text('No route'),
        ),
        body: const Center(child: Text('No active or completed trip to show.')),
      );
    }

    final isCompleted = trip.isClosed;

    // Smart route guide: load the shop briefs and watch for the nearest shop.
    final orgId = ref.read(orgIdProvider);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final guide = ref.read(routeGuideProvider.notifier);
      if (isCompleted) {
        guide.stop();
      } else {
        guide.ensure(orgId, trip.stopSnapshot, state.geofenceRadiusMeters);
      }
    });

    return Scaffold(
      appBar: AppBar(
        leading: const BackButton(),
        title: Text(
          trip.routeName,
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
        ),
        actions: [
          if (trip.isFree && !isCompleted)
            IconButton(
              tooltip: 'Add customer',
              icon: const Icon(Icons.person_add_alt_1),
              onPressed: () => _addFreeCustomer(trip),
            ),
          Padding(
            padding: const EdgeInsets.only(right: 16),
            child: Center(
              child: StatusBadge(
                label: isCompleted ? 'Completed' : 'In progress',
                tone:
                    isCompleted ? StatusBadgeTone.success : StatusBadgeTone.info,
              ),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          _ProgressHeader(trip: trip),
          if (trip.isFree && !isCompleted)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: () => _addFreeCustomer(trip),
                  icon: const Icon(Icons.person_add_alt_1, size: 18),
                  label: Text(trip.stopSnapshot.isEmpty
                      ? 'Add first customer'
                      : 'Add customer'),
                ),
              ),
            ),
          // Free route, no customer needed: the GPS point is the visit.
          if (trip.isFree && !isCompleted)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                FreeVisitButton(busy: _freeBusy, step: _freeStep, onPressed: _markFreeVisit),
                // The visits marked so far, as a list (not just a count).
                FutureBuilder<List<Map<String, dynamic>>>(
                  key: ValueKey('free_${trip.id}_$_freeTick'),
                  future: FreeVisits.forTrip(ref.read(appDatabaseProvider), trip.id),
                  builder: (ctx, snap) => FreeVisitsList(rows: snap.data ?? const []),
                ),
              ]),
            ),
          if (!isCompleted) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: TextField(
                controller: _searchCtrl,
                onChanged: (_) => setState(() {}),
                style: const TextStyle(fontSize: 14),
                decoration: const InputDecoration(
                  isDense: true,
                  contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  hintText: 'Search stops...',
                  prefixIcon: Icon(Icons.search, size: 18),
                ),
              ),
            ),
          ],
          Expanded(
            child: _StopsList(
              trip: trip,
              filtered: _filter(trip),
              readOnly: isCompleted,
              onMarkVisit: _openMarkVisit,
              onSkip: _openSkip,
              refreshing: _healing,
              onRefreshCustomers: () => _healCustomers(refresh: true),
            ),
          ),
          if (!isCompleted)
            _SlideToComplete(onComplete: _completeTrip)
          else
            _CompletedFooter(onStartAgain: () => Navigator.of(context).pop(), onExport: () => _showExport(trip)),
        ],
      ),
    );
  }
}

/// The route header, collapsed to one line.
///
/// It previously stacked a progress bar, a collection strip, and a four-cell KPI
/// row — around 200px before the first stop appeared. A rep with 30 stops spends
/// the day scrolling past figures they glance at once. So: a single summary line
/// they can tap to expand when they actually want the breakdown.
class _ProgressHeader extends ConsumerStatefulWidget {
  final Trip trip;
  const _ProgressHeader({required this.trip});

  @override
  ConsumerState<_ProgressHeader> createState() => _ProgressHeaderState();
}

class _ProgressHeaderState extends ConsumerState<_ProgressHeader> {
  bool _expanded = false;

  /// Display only: stops on this route with at least one order by this
  /// salesperson since the route started. Reads the same per-shop count the
  /// stop's Order button already shows (fieldOrderCountProvider, same key).
  int _stopsWithOrders(Trip trip) {
    final uid = ref.watch(authControllerProvider).valueOrNull?.id ?? '';
    if (uid.isEmpty) return 0;
    final since = trip.startedAt.millisecondsSinceEpoch;
    var n = 0;
    for (final c in trip.stopSnapshot) {
      final count = ref.watch(fieldOrderCountProvider('${c.id}|$uid|$since')).valueOrNull ?? 0;
      if (count > 0) n++;
    }
    return n;
  }

  @override
  Widget build(BuildContext context) {
    final trip = widget.trip;
    final pct = trip.completionPercent.round();
    final collected = trip.visits.fold<int>(0, (sum, v) => sum + v.amount);
    final receipts = trip.visits.where((v) => v.amount > 0).length;
    final orders = _stopsWithOrders(trip);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        decoration: BoxDecoration(
          color: Theme.of(context).cardColor,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppColors.borderLight),
        ),
        child: Column(children: [
          InkWell(
            onTap: () => setState(() => _expanded = !_expanded),
            child: Row(children: [
              // Progress ring beats a full-width bar: same information, a tenth
              // of the width.
              SizedBox(
                width: 32, height: 32,
                child: Stack(alignment: Alignment.center, children: [
                  CircularProgressIndicator(
                    value: trip.completionPercent / 100,
                    strokeWidth: 3.5,
                    backgroundColor: AppColors.borderLight,
                    valueColor: const AlwaysStoppedAnimation(AppColors.primary),
                  ),
                  Text('$pct',
                      style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w800)),
                ]),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(children: [
                      _Pip(trip.verifiedCount, AppColors.success, Icons.check),
                      const SizedBox(width: 10),
                      _Pip(trip.outsideCount, AppColors.warningDark, Icons.warning_amber_rounded),
                      const SizedBox(width: 10),
                      _Pip(trip.pendingCount, AppColors.primary,
                          trip.isClosed ? Icons.remove_circle_outline : Icons.schedule),
                      const SizedBox(width: 10),
                      Text('Orders $orders',
                          style: const TextStyle(
                              fontSize: 13, fontWeight: FontWeight.w800, color: _kOrderBlue)),
                    ]),
                    const SizedBox(height: 3),
                    Text(
                      collected > 0
                          ? 'Rs ${_thousands(collected)} collected · $receipts receipt${receipts == 1 ? '' : 's'}'
                          : 'Nothing collected yet',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: collected > 0 ? AppColors.success : AppColors.textSecondaryLight,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(_expanded ? Icons.expand_less : Icons.expand_more,
                  size: 20, color: AppColors.textSecondaryLight),
            ]),
          ),
          if (_expanded) ...[
            const SizedBox(height: 12),
            const Divider(height: 1),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                StatusCountCell(
                  icon: Icons.check_circle,
                  iconColor: AppColors.success,
                  count: trip.verifiedCount,
                  label: 'Verified',
                ),
                StatusCountCell(
                  icon: Icons.warning_amber_rounded,
                  iconColor: AppColors.warningDark,
                  count: trip.outsideCount,
                  label: 'Outside',
                ),
                StatusCountCell(
                  icon: trip.isClosed ? Icons.remove_circle_outline : Icons.schedule,
                  iconColor: AppColors.primary,
                  count: trip.pendingCount,
                  // Once the trip is closed nothing can still be "pending" —
                  // customers that never got a real visit are "Missed".
                  label: trip.isClosed ? 'Missed' : 'Pending',
                ),
                StatusCountCell(
                  icon: Icons.shopping_cart_outlined,
                  iconColor: _kOrderBlue,
                  count: orders,
                  label: 'Orders',
                ),
              ],
            ),
          ],
        ]),
      ),
    );
  }
}

// Mockup colours for order states (display only).
const _kOrderBlue = Color(0xFF1D4ED8);
const _kOrderGreen = Color(0xFF047857);

/// A count with an icon, small enough for four to sit on one line.
class _Pip extends StatelessWidget {
  final int count;
  final Color color;
  final IconData icon;
  const _Pip(this.count, this.color, this.icon);

  @override
  Widget build(BuildContext context) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: color),
          const SizedBox(width: 2),
          Text('$count',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: color)),
        ],
      );
}

class _StopsList extends ConsumerWidget {
  final Trip trip;
  final List<Customer> filtered;
  final bool readOnly;
  final Future<void> Function(Customer) onMarkVisit;
  final Future<void> Function(Customer) onSkip;

  /// A route with no customers on the phone shows a notice with a button that fetches them.
  final bool refreshing;
  final VoidCallback onRefreshCustomers;

  const _StopsList({
    required this.trip,
    required this.filtered,
    required this.readOnly,
    required this.onMarkVisit,
    required this.onSkip,
    required this.refreshing,
    required this.onRefreshCustomers,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final locCfg = ref.watch(fieldLocationConfigProvider).valueOrNull ?? FieldLocationConfig.off;
    // Admin Settings → Wrong-location warnings (OFF: no flag on stops).
    final warn = ref.watch(locFixWarningProvider).valueOrNull ?? const LocFixWarning(true, 'en');
    final suspect = warn.on ? (ref.watch(suspectLocationIdsProvider).valueOrNull ?? const <String>{}) : const <String>{};
    Future<void> capture(Customer c) async {
      final limit = ref.read(tripControllerProvider).valueOrNull?.accuracyWarnThresholdMeters ?? 50;
      final r = await FieldLocationCapture.run(context, ref,
          customerId: c.id, shopName: c.shopName, shopCode: c.code, accuracyLimitMeters: limit);
      if (r != null) {
        ref.read(tripControllerProvider.notifier).updateStopLocation(c.id, r.$1, r.$2);
      }
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      children: [
        if (!trip.isFree && !readOnly && trip.stopSnapshot.isEmpty)
          EmptyRouteNotice(refreshing: refreshing, onRefresh: onRefreshCustomers),
        for (int i = 0; i < filtered.length; i++) ...[
          _StopCard(
            index: trip.stopSnapshot.indexOf(filtered[i]) + 1,
            customer: filtered[i],
            visit: ref
                .read(tripControllerProvider.notifier)
                .latestVisitFor(filtered[i].id),
            // All of this stop's visits, oldest → newest, so multiple same-day
            // collections each render as their own line. Sourced from the same
            // notifier state as latestVisitFor above, so a just-added second
            // collection appears immediately.
            collections: [
              for (final v in (ref
                          .read(tripControllerProvider)
                          .valueOrNull
                          ?.active
                          ?.visits ??
                      const <Visit>[]))
                if (v.customerId == filtered[i].id) v,
            ]..sort((a, b) => a.timestamp.compareTo(b.timestamp)),
            canVisit:
                ref.read(tripControllerProvider.notifier).canVisit(filtered[i].id),
            readOnly: readOnly,
            onMarkVisit: () => onMarkVisit(filtered[i]),
            onSkip: () => onSkip(filtered[i]),
            locationSuspect: filtered[i].hasLocation && suspect.contains(filtered[i].id),
            warning: warn,
            onAddLocation: !readOnly &&
                    locCfg.allows(hasLocation: filtered[i].hasLocation, suspect: suspect.contains(filtered[i].id))
                ? () => capture(filtered[i])
                : null,
          ),
          const SizedBox(height: 8),
        ],
      ],
    );
  }
}

class _StopCard extends StatefulWidget {
  final int index;
  static const _tones = {
    VisitStatus.verified: AppColors.success,
    VisitStatus.outside: AppColors.warningDark,
    VisitStatus.noLocation: AppColors.warningDark,
    VisitStatus.skipped: AppColors.textSecondaryLight,
  };

  final Customer customer;
  final Visit? visit;
  final List<Visit> collections;
  final bool canVisit;
  final bool readOnly;
  final VoidCallback onMarkVisit;
  final VoidCallback onSkip;
  /// Add / update the shop location from here (null = not allowed).
  final VoidCallback? onAddLocation;
  /// Saved location is shared with a different shop — needs recapturing.
  final bool locationSuspect;
  final LocFixWarning warning;

  const _StopCard({
    required this.index,
    required this.customer,
    required this.visit,
    required this.collections,
    required this.canVisit,
    required this.readOnly,
    required this.onMarkVisit,
    required this.onSkip,
    this.onAddLocation,
    this.locationSuspect = false,
    this.warning = const LocFixWarning(true, 'en'),
  });

  @override
  State<_StopCard> createState() => _StopCardState();
}

class _StopCardState extends State<_StopCard> {
  /// A finished stop starts collapsed, but the rep can open it again — to
  /// re-check a phone number, reopen the map, or place an order for a shop they
  /// have already collected from. Collapsing must not mean losing access.
  bool _open = false;

  int get index => widget.index;
  Customer get customer => widget.customer;
  Visit? get visit => widget.visit;
  List<Visit> get collections => widget.collections;
  bool get canVisit => widget.canVisit;
  bool get readOnly => widget.readOnly;
  VoidCallback get onMarkVisit => widget.onMarkVisit;
  VoidCallback get onSkip => widget.onSkip;

  void _snack(BuildContext context, String msg) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg)));
  }

  /// Dial the customer's phone via the device dialer. No-ops with a hint
  /// when the shop has no number on file rather than a dead tap.
  Future<void> _callCustomer(BuildContext context) async {
    final phone = customer.phone.trim();
    if (phone.isEmpty) {
      _snack(context, 'No phone number saved for ${customer.shopName}');
      return;
    }
    final uri = Uri(scheme: 'tel', path: phone);
    try {
      final ok = await launchUrl(uri);
      if (!ok && context.mounted) _snack(context, 'Could not open the dialer');
    } catch (_) {
      if (context.mounted) _snack(context, 'Could not open the dialer');
    }
  }

  /// Open Google Maps directions to the customer. Uses stored coordinates
  /// when available; otherwise falls back to a maps search on the shop name
  /// and address so the button still does something useful.
  Future<void> _openDirections(BuildContext context) async {
    final Uri uri;
    if (customer.hasLocation) {
      uri = Uri.parse(
          'https://www.google.com/maps/dir/?api=1&destination=${customer.latitude},${customer.longitude}');
    } else {
      final q = [customer.shopName, customer.address]
          .where((s) => s.trim().isNotEmpty)
          .join(', ');
      if (q.isEmpty) {
        _snack(context, 'No location or address for ${customer.shopName}');
        return;
      }
      uri = Uri.parse(
          'https://www.google.com/maps/search/?api=1&query=${Uri.encodeComponent(q)}');
    }
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok && context.mounted) _snack(context, 'Could not open maps');
    } catch (_) {
      if (context.mounted) _snack(context, 'Could not open maps');
    }
  }

  Widget _collapsed(BuildContext context, VisitStatus status) {
    final tone = _StopCard._tones[status] ?? AppColors.textSecondaryLight;
    // Sum across every collection at this stop so the one-liner reflects the
    // full amount (morning + evening), not just the most recent visit.
    final amount = collections.fold<int>(0, (s, v) => s + v.amount);
    return InkWell(
      onTap: () => setState(() => _open = true),
      borderRadius: BorderRadius.circular(10),
      child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.borderLight),
      ),
      child: Row(children: [
        SizedBox(
          width: 22,
          child: Text('$index',
              style: const TextStyle(
                  fontSize: 11, color: AppColors.textSecondaryLight,
                  fontWeight: FontWeight.w600)),
        ),
        Icon(
          status == VisitStatus.verified ? Icons.check_circle
            : status == VisitStatus.skipped ? Icons.skip_next
            : Icons.warning_amber_rounded,
          size: 16, color: tone,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(customer.shopName,
              style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
              maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        if (!customer.hasLocation) ...[
          const Icon(Icons.location_off, size: 15, color: AppColors.danger),
          const SizedBox(width: 6),
        ],
        _OrderPill(customer: customer),
        if (amount > 0) ...[
          Text('Rs ${_thousands(amount)}',
              style: const TextStyle(
                  fontSize: 13, fontWeight: FontWeight.w800,
                  color: AppColors.success)),
        ] else
          Text(visitOutcomeOf(status, amount).label,
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: tone)),
        const SizedBox(width: 2),
        NplRocket(customerId: customer.id),
        GuideIcon(customer: customer, size: 22),
        const SizedBox(width: 4),
        const Icon(Icons.expand_more, size: 17, color: AppColors.textSecondaryLight),
      ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final status = visit?.status;

    // A visited stop collapses to a single line — even if it can still be
    // collected from again. A rep on a 30-stop route should not scroll past a
    // full card for a shop they finished an hour ago. Tapping the line reopens
    // it (to collect again, check a number, or place an order). Keying this on
    // "has a visit" rather than "can't revisit" is what keeps re-collectable
    // stops collapsible.
    final settled = status != null;
    if (settled && !readOnly && !_open) return _collapsed(context, status);

    // An expanded-but-settled stop gets a tap target to fold it away again.
    if (settled && !readOnly && _open) {
      return Stack(children: [
        _fullCard(context, status),
        Positioned(
          top: 4, right: 4,
          child: InkWell(
            onTap: () => setState(() => _open = false),
            borderRadius: BorderRadius.circular(20),
            child: const Padding(
              padding: EdgeInsets.all(6),
              child: Icon(Icons.expand_less, size: 20, color: AppColors.textSecondaryLight),
            ),
          ),
        ),
      ]);
    }

    return _fullCard(context, status);
  }

  Widget _fullCard(BuildContext context, VisitStatus? status) {
    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.borderLight),
      ),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: AppColors.borderLight,
                  borderRadius: BorderRadius.circular(8),
                ),
                alignment: Alignment.center,
                child: Text(
                  '$index',
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    color: AppColors.textSecondaryLight,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Flexible(
                        child: Text(
                          customer.shopName,
                          style: const TextStyle(
                              fontSize: 15, fontWeight: FontWeight.w700),
                        ),
                      ),
                      if (!customer.hasLocation) ...[
                        const SizedBox(width: 6),
                        InkWell(
                          onTap: widget.onAddLocation,
                          borderRadius: BorderRadius.circular(12),
                          child: const Tooltip(
                            message: 'No saved location',
                            child: Icon(Icons.location_off,
                                size: 18, color: AppColors.danger),
                          ),
                        ),
                      ],
                      const SizedBox(width: 4),
                      GuideIcon(customer: customer, opened: _open),
                    ]),
                    if (widget.locationSuspect)
                      InkWell(
                        onTap: widget.onAddLocation,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 3),
                          // Urdu only: icon on the right, text reading right-to-left.
                          child: Row(
                              textDirection: widget.warning.en ? TextDirection.ltr : TextDirection.rtl,
                              crossAxisAlignment: CrossAxisAlignment.start, children: [
                            const Padding(
                              padding: EdgeInsets.only(top: 1),
                              child: Icon(Icons.wrong_location_outlined, size: 15, color: Color(0xFFD97706)),
                            ),
                            const SizedBox(width: 4),
                            Expanded(
                              child: BiText(widget.warning,
                                  en: 'Saved location looks wrong — capture it at the shop',
                                  ur: 'اس دکان کی محفوظ لوکیشن غلط لگ رہی ہے — دکان پر جا کر لوکیشن لیں',
                                  style: const TextStyle(
                                      fontSize: 12, fontWeight: FontWeight.w600, color: Color(0xFFD97706))),
                            ),
                          ]),
                        ),
                      ),
                    if (customer.address.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        customer.address,
                        style: const TextStyle(
                          color: AppColors.textSecondaryLight,
                          fontSize: 13,
                        ),
                      ),
                    ],
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        const Icon(Icons.phone,
                            size: 12, color: AppColors.textSecondaryLight),
                        const SizedBox(width: 4),
                        Text(
                          customer.phone,
                          style: const TextStyle(
                              color: AppColors.textSecondaryLight, fontSize: 12),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        if (customer.category != null)
                          _MiniChip(text: customer.category!),
                        if (customer.group != null)
                          _MiniChip(text: customer.group!),
                        _MiniChip(text: '#${customer.code}'),
                      ],
                    ),
                  ],
                ),
              ),
              if (status != null)
                _statusBadge(status, collections.fold<int>(0, (s, v) => s + v.amount),
                    collections.isEmpty ? null : collections.last),
            ],
          ),
          NplStopStrip(customerId: customer.id),
          if (collections.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (final v in collections) ...[
              _VisitMeta(visit: v),
              if (!identical(v, collections.last)) const SizedBox(height: 4),
            ],
          ],
          if (!readOnly) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                // No saved location → no Directions (a name search sends the
                // rep to the wrong shop as often as the right one).
                if (customer.hasLocation) ...[
                  _SquareAction(
                    icon: Icons.directions,
                    color: AppColors.primary,
                    borderColor: AppColors.borderLight,
                    tooltip: 'Directions',
                    onPressed: () => _openDirections(context),
                  ),
                  const SizedBox(width: 6),
                ],
                _SquareAction(
                  icon: Icons.phone,
                  color: AppColors.successDark,
                  borderColor: AppColors.borderLight,
                  tooltip: 'Call',
                  onPressed: () => _callCustomer(context),
                ),
                if (widget.onAddLocation != null) ...[
                  const SizedBox(width: 6),
                  _SquareAction(
                    icon: Icons.add_location_alt_outlined,
                    color: customer.hasLocation && !widget.locationSuspect ? AppColors.textSecondaryLight : AppColors.danger,
                    borderColor:
                        customer.hasLocation && !widget.locationSuspect ? AppColors.borderLight : AppColors.danger,
                    tooltip: customer.hasLocation ? 'Update shop location' : 'Add shop location',
                    onPressed: widget.onAddLocation,
                  ),
                ],
                const SizedBox(width: 6),
                Expanded(child: _OrderButton(customer: customer)),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                // No "Skip" any more: a stop is either marked (Visited /
                // Outside geofence / Not verified) or stays Not visited.
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: canVisit ? onMarkVisit : null,
                    icon: Icon(collections.any((v) => v.amount > 0) ? Icons.add_card : Icons.check_circle_outline, size: 18),
                    label: Text(collections.any((v) => v.amount > 0)
                        ? 'Add payment'
                        : (visit != null ? 'Mark Again' : 'Mark visit')),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.primary,
                      minimumSize: const Size(0, 44),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                      textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                      disabledBackgroundColor: AppColors.borderLight,
                      disabledForegroundColor: AppColors.textTertiaryLight,
                    ),
                  ),
                ),
              ],
            ),
            if (!canVisit && visit != null) ...[
              const SizedBox(height: 6),
              Text(
                visit!.status == VisitStatus.skipped
                    ? 'Skipped for today.'
                    : 'Closed for today (amount collected).',
                style: const TextStyle(
                  color: AppColors.textSecondaryLight,
                  fontSize: 12,
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _statusBadge(VisitStatus s, int collected, [Visit? v]) {
    final o = visitOutcomeOf(s, collected, v);
    switch (o) {
      case VisitOutcome.visited:
        return StatusBadge(label: o.label, tone: StatusBadgeTone.success);
      case VisitOutcome.outsideGeofence:
        return StatusBadge(label: o.label, tone: StatusBadgeTone.warning);
      case VisitOutcome.noGps:
      case VisitOutcome.noLocation:
      case VisitOutcome.notVerified:
        return StatusBadge(label: o.label, tone: StatusBadgeTone.danger);
      case VisitOutcome.skipped:
      case VisitOutcome.notVisited:
        return StatusBadge(label: o.label, tone: StatusBadgeTone.neutral);
    }
  }
}

class _VisitMeta extends StatelessWidget {
  final Visit visit;
  const _VisitMeta({required this.visit});

  @override
  Widget build(BuildContext context) {
    final parts = <String>[];
    if (visit.isAdhoc) parts.add('Ad-hoc receipt');
    if (visit.amount > 0) parts.add('Rs ${visit.amount}');
    if (visit.receiptNumber != null) parts.add('CR# ${visit.receiptNumber}');
    if (visit.distanceMeters != null) {
      parts.add(GeoUtils.formatDistance(visit.distanceMeters!));
    }
    final time = TimeOfDay.fromDateTime(visit.timestamp).format(context);
    parts.add(time);

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: AppColors.scaffoldLight,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          const Icon(Icons.info_outline,
              size: 14, color: AppColors.textSecondaryLight),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              parts.join(' · '),
              style: const TextStyle(
                fontSize: 12,
                color: AppColors.textSecondaryLight,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MiniChip extends StatelessWidget {
  final String text;
  const _MiniChip({required this.text});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: AppColors.borderLight,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        text,
        style: const TextStyle(
          fontSize: 11,
          color: AppColors.textSecondaryLight,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}

/// Slide-to-confirm bar (replaces the native Slidable for zero deps).
class _SlideToComplete extends StatefulWidget {
  /// Awaited; if the route is still open afterwards (e.g. the rider chose
  /// "Keep going"), the handle springs back.
  final Future<void> Function() onComplete;
  const _SlideToComplete({required this.onComplete});

  @override
  State<_SlideToComplete> createState() => _SlideToCompleteState();
}

class _SlideToCompleteState extends State<_SlideToComplete> {
  double _dragX = 0;
  bool _busy = false;
  static const double _trackInset = 4;
  static const double _handleSize = 44;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final maxDrag = constraints.maxWidth - _handleSize - _trackInset * 2;
            final ratio = (_dragX / maxDrag).clamp(0.0, 1.0);
            return Container(
              height: 52,
              decoration: BoxDecoration(
                color: AppColors.successLight,
                borderRadius: BorderRadius.circular(26),
                border: Border.all(color: AppColors.success.withOpacity(0.4)),
              ),
              child: Stack(
                children: [
                  Center(
                    child: Opacity(
                      opacity: (1 - ratio).clamp(0.0, 1.0),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: const [
                          Text(
                            'Slide to complete route',
                            style: TextStyle(
                              color: AppColors.successDark,
                              fontWeight: FontWeight.w600,
                              fontSize: 15,
                            ),
                          ),
                          SizedBox(width: 8),
                          Icon(Icons.arrow_forward,
                              color: AppColors.successDark, size: 18),
                        ],
                      ),
                    ),
                  ),
                  Positioned(
                    left: _trackInset + _dragX,
                    top: _trackInset,
                    bottom: _trackInset,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onHorizontalDragUpdate: (d) {
                        if (_busy) return;
                        setState(() {
                          _dragX = (_dragX + d.delta.dx).clamp(0.0, maxDrag);
                        });
                      },
                      onHorizontalDragEnd: (_) async {
                        if (_busy) return;
                        if (_dragX >= maxDrag * 0.85) {
                          _busy = true;
                          setState(() => _dragX = maxDrag);
                          try {
                            // Never wait forever: if GPS or the network stalls,
                            // the handle springs back so the rider can retry.
                            await widget.onComplete()
                                .timeout(const Duration(seconds: 25));
                          } catch (e) {
                            if (mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(e is TimeoutException
                                      ? 'Taking too long — slide again to end the route.'
                                      : '$e'.replaceFirst('Bad state: ', '')),
                                  behavior: SnackBarBehavior.floating,
                                ),
                              );
                            }
                          } finally {
                            _busy = false;
                            if (mounted) setState(() => _dragX = 0);
                          }
                        } else {
                          setState(() => _dragX = 0);
                        }
                      },
                      child: Container(
                        width: _handleSize,
                        decoration: const BoxDecoration(
                          color: AppColors.success,
                          shape: BoxShape.circle,
                        ),
                        alignment: Alignment.center,
                        child: const Icon(Icons.chevron_right,
                            color: Colors.white, size: 22),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

class _CompletedFooter extends StatelessWidget {
  final VoidCallback onStartAgain;
  final VoidCallback onExport;

  const _CompletedFooter({required this.onStartAgain, required this.onExport});

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        decoration: BoxDecoration(
          color: Theme.of(context).cardColor,
          border: const Border(top: BorderSide(color: AppColors.borderLight)),
        ),
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.textPrimaryLight.withOpacity(0.9),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: const [
                  Icon(Icons.check_circle, color: Colors.white, size: 18),
                  SizedBox(width: 10),
                  Text(
                    'Route completed!',
                    style: TextStyle(
                        color: Colors.white, fontWeight: FontWeight.w600),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: onStartAgain,
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('Back to home'),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 48),
                  foregroundColor: AppColors.successDark,
                  side: const BorderSide(color: AppColors.success),
                ),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: onExport,
                icon: const Icon(Icons.picture_as_pdf_outlined, size: 18),
                label: const Text('Export report'),
                style: ElevatedButton.styleFrom(
                  minimumSize: const Size(0, 48),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 12500 -> 12,500. Reps read these numbers aloud to shopkeepers; an unspaced
/// figure invites a misread.
String _thousands(int v) {
  final s = v.toString();
  final b = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    if (i > 0 && (s.length - i) % 3 == 0) b.write(',');
    b.write(s[i]);
  }
  return b.toString();
}

/// Free-route "Add customer" picker: search existing customers and pick one to
/// add as a stop. Excludes customers already on the route (once per free route).
class _FreeCustomerPickerSheet extends ConsumerStatefulWidget {
  final Set<String> excludeIds;
  const _FreeCustomerPickerSheet({required this.excludeIds});

  @override
  ConsumerState<_FreeCustomerPickerSheet> createState() =>
      _FreeCustomerPickerSheetState();
}

class _FreeCustomerPickerSheetState
    extends ConsumerState<_FreeCustomerPickerSheet> {
  final _ctrl = TextEditingController();
  List<Customer> _results = const [];
  bool _searching = false;
  Timer? _debounce;

  @override
  void dispose() {
    _debounce?.cancel();
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _search(String raw) async {
    final q = raw.trim();
    if (q.isEmpty) {
      setState(() {
        _results = const [];
        _searching = false;
      });
      return;
    }
    setState(() => _searching = true);
    try {
      final repo = ref.read(salespersonRepositoryProvider);
      final rows = await repo.searchCustomers(q);
      if (!mounted) return;
      setState(() {
        _results =
            rows.where((c) => !widget.excludeIds.contains(c.id)).toList();
        _searching = false;
      });
    } catch (_) {
      if (mounted) setState(() => _searching = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SafeArea(
        top: false,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            width: 40,
            height: 4,
            margin: const EdgeInsets.symmetric(vertical: 10),
            decoration: BoxDecoration(
                color: AppColors.borderLight,
                borderRadius: BorderRadius.circular(2)),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text('Add customer',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: TextField(
              controller: _ctrl,
              autofocus: true,
              onChanged: (v) {
                _debounce?.cancel();
                _debounce =
                    Timer(const Duration(milliseconds: 300), () => _search(v));
              },
              decoration: InputDecoration(
                hintText: 'Search by name, code or phone',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _searching
                    ? const Padding(
                        padding: EdgeInsets.all(12),
                        child: SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2)))
                    : null,
                isDense: true,
                border:
                    OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
              ),
            ),
          ),
          Flexible(
            child: _results.isEmpty
                ? Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      _ctrl.text.trim().isEmpty
                          ? 'Type to search your customers.'
                          : (_searching ? '' : 'No matching customers.'),
                      style:
                          const TextStyle(color: AppColors.textSecondaryLight),
                    ),
                  )
                : ListView.builder(
                    shrinkWrap: true,
                    itemCount: _results.length,
                    itemBuilder: (_, i) {
                      final c = _results[i];
                      final sub = [
                        if (c.code.isNotEmpty) c.code,
                        if (c.address.isNotEmpty) c.address,
                      ].join(' · ');
                      return ListTile(
                        leading: const Icon(Icons.storefront_outlined,
                            color: AppColors.primary),
                        title: Text(c.shopName,
                            style: const TextStyle(fontWeight: FontWeight.w600)),
                        subtitle: sub.isEmpty
                            ? null
                            : Text(sub,
                                maxLines: 1, overflow: TextOverflow.ellipsis),
                        onTap: () => Navigator.of(context).pop(c),
                      );
                    },
                  ),
          ),
          const SizedBox(height: 8),
        ]),
      ),
    );
  }
}

/// "Order" button on a stop. Once an order has been placed for this shop
/// during the current route it turns green with a tick and the count
/// (✓ 1, ✓ 2 …) — tapping it still opens a new order.
class _OrderButton extends ConsumerWidget {
  final Customer customer;
  const _OrderButton({required this.customer});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final uid = ref.watch(authControllerProvider).valueOrNull?.id ?? '';
    final trip = ref.watch(tripControllerProvider).valueOrNull?.active;
    final now = DateTime.now();
    final since = trip?.startedAt ?? DateTime(now.year, now.month, now.day);
    final count = uid.isEmpty
        ? 0
        : (ref.watch(fieldOrderCountProvider('${customer.id}|$uid|${since.millisecondsSinceEpoch}')).valueOrNull ?? 0);
    final done = count > 0;
    final color = done ? AppColors.success : AppColors.primary;
    final fg = done ? _kOrderGreen : _kOrderBlue;
    return OutlinedButton(
      onPressed: () => OrderCreateModal.show(
        context,
        customerId: customer.id,
        customerName: customer.shopName,
        customerCode: customer.code,
      ),
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(0, 44),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        foregroundColor: fg,
        backgroundColor: done ? AppColors.successLight : Theme.of(context).cardColor,
        side: BorderSide(color: color),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.add_shopping_cart, size: 18),
        const SizedBox(width: 6),
        Flexible(
          child: Text(done ? 'Order ✓ $count' : 'Order',
              maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      ]),
    );
  }
}

/// A 44×44 outlined square action (Directions, Call, Location) on a stop card.
/// Visual wrapper only: the tap goes straight to [onPressed].
class _SquareAction extends StatelessWidget {
  final IconData icon;
  final Color color;
  final Color borderColor;
  final String tooltip;
  final VoidCallback? onPressed;
  const _SquareAction({
    required this.icon,
    required this.color,
    required this.borderColor,
    required this.tooltip,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 44,
      height: 44,
      child: IconButton(
        icon: Icon(icon, size: 20),
        color: color,
        tooltip: tooltip,
        onPressed: onPressed,
        padding: EdgeInsets.zero,
        style: IconButton.styleFrom(
          fixedSize: const Size(44, 44),
          minimumSize: const Size(44, 44),
          backgroundColor: Theme.of(context).cardColor,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8),
            side: BorderSide(color: borderColor),
          ),
        ),
      ),
    );
  }
}

/// Small green "Order ✓" pill on a folded stop when this salesperson has
/// placed an order there during the current route. Reads the same count, with
/// the same key, as [_OrderButton]; shows nothing when there is none.
class _OrderPill extends ConsumerWidget {
  final Customer customer;
  const _OrderPill({required this.customer});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final uid = ref.watch(authControllerProvider).valueOrNull?.id ?? '';
    final trip = ref.watch(tripControllerProvider).valueOrNull?.active;
    final now = DateTime.now();
    final since = trip?.startedAt ?? DateTime(now.year, now.month, now.day);
    final count = uid.isEmpty
        ? 0
        : (ref.watch(fieldOrderCountProvider('${customer.id}|$uid|${since.millisecondsSinceEpoch}')).valueOrNull ?? 0);
    if (count <= 0) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(
          color: AppColors.successLight,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          count > 1 ? 'Order ✓ $count' : 'Order ✓',
          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: _kOrderGreen),
        ),
      ),
    );
  }
}
