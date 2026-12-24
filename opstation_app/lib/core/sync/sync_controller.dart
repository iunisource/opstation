import '../services/sos_service.dart';
import '../../features/driver/services/vehicle_issue_service.dart';
import 'dart:convert';
import '../../features/storekeeper/storekeeper_guard.dart';
import 'dart:async';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../services/sms_service.dart';
import '../services/notification_service.dart';
import '../../features/auth/providers/auth_controller.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../database/app_database.dart';
import '../database/app_database_provider.dart';
import '../supabase/supabase_pull_service.dart';
import '../supabase/supabase_sync_service.dart';
import 'connectivity_service.dart';
import 'trip_stops_synced.dart';
import '../utils/free_visits.dart';
import '../utils/stop_order.dart';
import '../../features/reports/services/nominatim_client.dart';
import '../../features/surveyor/services/survey_audit_service.dart';
import '../../features/surveyor/services/survey_location_service.dart';

enum SyncState { synced, syncing, error, offline }

class SyncStatus {
  final SyncState state;
  final int pendingCount;
  final int rejectedCount;
  final DateTime? lastSyncedAt;

  const SyncStatus({
    required this.state,
    required this.pendingCount,
    required this.rejectedCount,
    this.lastSyncedAt,
  });

  SyncStatus copyWith({
    SyncState? state,
    int? pendingCount,
    int? rejectedCount,
    DateTime? lastSyncedAt,
  }) {
    return SyncStatus(
      state: state ?? this.state,
      pendingCount: pendingCount ?? this.pendingCount,
      rejectedCount: rejectedCount ?? this.rejectedCount,
      lastSyncedAt: lastSyncedAt ?? this.lastSyncedAt,
    );
  }
}

/// The sync cycle runs every 30 seconds. A failure that repeats must not send
/// an event to Sentry each time, so each call site reports at most once per
/// 30 minutes.
final Map<String, DateTime> _sentryLastSent = {};
Future<void> _captureThrottled(String key, Object e, StackTrace st) async {
  final now = DateTime.now();
  final last = _sentryLastSent[key];
  if (last != null && now.difference(last) < const Duration(minutes: 30))
    return;
  _sentryLastSent[key] = now;
  await Sentry.captureException(e, stackTrace: st);
}

class SyncController extends Notifier<SyncStatus> {
  Timer? _retryTimer;
  StreamSubscription<bool>? _onlineSub;
  bool _currentlyOnline = true;
  bool _flushing = false;

  AppDatabase get _db => ref.read(appDatabaseProvider);
  SupabaseSyncService get _supabase => ref.read(supabaseSyncServiceProvider);

  /// What the phone's idle-nudge alarms were last planned for (route + last
  /// activity), so they are only re-planned when that changes. 'none' = cancelled.
  String? _idleSig;
  final List<StreamSubscription<dynamic>> _idleSubs = [];

  /// Nudges a rep whose route has been open but untouched for an hour.
  ///
  /// Routes left running to the 23:00 cut-off are common — the rep finishes
  /// their day and simply doesn't close the route, so it stays "in progress"
  /// in monitoring and the cut-off has to guillotine it. This fires a local
  /// notification (device-generated, so it works offline) after 60 minutes
  /// with no visit marked, then every 30 minutes until they act.
  ///
  /// The nudges are planned with the phone's alarm clock (see
  /// NotificationService.scheduleIdleNudges), so they fire even when the app
  /// is in the background or closed. This method only keeps that plan in step
  /// with the route: it runs on the sync tick and whenever a trip or visit is
  /// written.
  ///
  /// Scoped to the signed-in user's own trip: an admin device holds other
  /// reps' trips too, and nudging an admin about someone else's route would
  /// be noise.
  Future<void> _checkIdleRoute() async {
    if (StorekeeperGuard.active) return;
    try {
      final userId = ref.read(authControllerProvider).valueOrNull?.id;
      if (userId == null || userId.isEmpty) {
        if (_idleSig != 'none') {
          _idleSig = 'none';
          await ref.read(notificationServiceProvider).cancelIdleNudges();
        }
        return;
      }

      final active = await (_db.select(_db.trips)
            ..where((t) => t.userId.equals(userId) & t.endedAt.isNull())
            ..orderBy([(t) => OrderingTerm.desc(t.startedAt)])
            ..limit(1))
          .getSingleOrNull();
      if (active == null) {
        if (_idleSig != 'none') {
          _idleSig = 'none';
          await ref.read(notificationServiceProvider).cancelIdleNudges();
        }
        return;
      }

      final visits = await (_db.select(_db.visits)
            ..where((v) => v.tripId.equals(active.id)))
          .get();
      var lastActivity = active.startedAt;
      for (final v in visits) {
        if (v.timestamp.isAfter(lastActivity)) lastActivity = v.timestamp;
      }

      final sig = '${active.id}|${lastActivity.millisecondsSinceEpoch}';
      if (sig == _idleSig) return;
      _idleSig = sig;
      await ref
          .read(notificationServiceProvider)
          .scheduleIdleNudges(lastActivity);
    } catch (_) {
      // Never let a reminder break the sync tick.
    }
  }

  /// Pushes trips without resurrecting ones the server has already closed.
  ///
  /// pushTrip is an upsert, so blindly pushing a local row whose `ended_at` is
  /// still null overwrites a server-side close — which is exactly how a trip
  /// shut by the 23:00 cut-off cron came back to life as "in progress" the
  /// next morning. The server is authoritative for cut-off, so when it reports
  /// a trip closed and the device still thinks it's open, we adopt the close
  /// locally instead of pushing over it.
  Future<void> _pushTripsRespectingServerClose(
    List<TripsData> trips, {
    String tag = 'sync',
  }) async {
    if (trips.isEmpty) return;
    final ids = trips.map((t) => t.id).toList();
    final closedOnServer = <String, DateTime>{};
    final serverRow = <String, Map<String, dynamic>>{};
    try {
      final client = Supabase.instance.client;
      // Batched: `in.(...)` rides in the URL, so a long id list 400s.
      for (var i = 0; i < ids.length; i += 40) {
        final batch = ids.sublist(i, i + 40 > ids.length ? ids.length : i + 40);
        final rows = await client
            .from('trips')
            .select('id, ended_at, close_reason, end_lat, end_lng')
            .inFilter('id', batch);
        for (final r in (rows as List)) {
          final m = Map<String, dynamic>.from(r as Map);
          final ended = m['ended_at'] as String?;
          if (ended != null) {
            closedOnServer[m['id'] as String] = DateTime.parse(ended);
            serverRow[m['id'] as String] = m;
          }
        }
      }
    } catch (e) {
      // Can't tell what the server holds — pushing now risks reopening a
      // closed trip, so skip this round. The 30s timer retries.
      SmsService.note('$tag: skipped trip push, server state unreadable — $e');
      return;
    }

    int pushed = 0, adopted = 0, failed = 0, repaired = 0;
    final sessionOrgId = ref.read(orgIdProvider);
    for (var t in trips) {
      final serverEnd = closedOnServer[t.id];
      if (serverEnd != null && t.endedAt == null) {
        // Was this trip reopened on purpose (same route started again today)?
        Map<String, dynamic>? reopen;
        try {
          final raw = await _db.getConfig('trip.reopen.${t.id}');
          if (raw != null)
            reopen = Map<String, dynamic>.from(jsonDecode(raw) as Map);
        } catch (_) {}
        final prevEnd = reopen?['ended'] == null
            ? null
            : DateTime.tryParse('${reopen!['ended']}');
        if (prevEnd != null &&
            serverEnd.difference(prevEnd).inSeconds.abs() <= 5) {
          // The server only holds the end we undid ourselves — push the reopen.
          // (falls through to the push below)
        } else if (prevEnd != null) {
          // Reopened, then closed by the cut-off without ending again: put the
          // salesperson's own earlier end back (time and location) unless they
          // visited shops after it, in which case keep the cut-off close.
          final later = await (_db.select(_db.visits)
                ..where((v) =>
                    v.tripId.equals(t.id) &
                    v.timestamp.isBiggerThanValue(prevEnd.toLocal())))
              .get();
          final restore = later.isEmpty;
          final row = serverRow[t.id] ?? const {};
          await (_db.update(_db.trips)..where((r) => r.id.equals(t.id))).write(
            restore
                ? TripsCompanion(
                    endedAt: Value(prevEnd.toLocal()),
                    closeReason: const Value('userEnded'),
                    endLat: Value((reopen!['lat'] as num?)?.toDouble()),
                    endLng: Value((reopen['lng'] as num?)?.toDouble()),
                  )
                : TripsCompanion(
                    endedAt: Value(serverEnd),
                    closeReason:
                        Value((row['close_reason'] as String?) ?? 'cutoff'),
                    endLat: Value((row['end_lat'] as num?)?.toDouble()),
                    endLng: Value((row['end_lng'] as num?)?.toDouble()),
                  ),
          );
          try {
            await _db.deleteConfig('trip.reopen.${t.id}');
          } catch (_) {}
          if (!restore) {
            adopted++;
            continue;
          }
          final fresh = await (_db.select(_db.trips)
                ..where((r) => r.id.equals(t.id)))
              .getSingleOrNull();
          if (fresh == null) continue;
          t = fresh; // push the restored end to the server below
        } else {
          // Closed on the server (cut-off, or ended on another device): take
          // the server's close exactly as it is — its reason and end location
          // too, so a later push can never wipe them.
          final row = serverRow[t.id] ?? const {};
          await (_db.update(_db.trips)..where((r) => r.id.equals(t.id))).write(
            TripsCompanion(
              endedAt: Value(serverEnd),
              closeReason: Value((row['close_reason'] as String?) ?? 'cutoff'),
              endLat: Value((row['end_lat'] as num?)?.toDouble()),
              endLng: Value((row['end_lng'] as num?)?.toDouble()),
            ),
          );
          adopted++;
          continue;
        }
      }
      // A trip written while orgIdProvider was still null carries no org, and
      // the `Tenant scoped` RLS policy (org_id = current_user_org_id()) then
      // rejects every push with 42501 — permanently, and silently. The rep
      // works all day while their route never reaches the server. Stamp the
      // session's org onto such rows before pushing, and persist the repair.
      if ((t.orgId == null || t.orgId!.isEmpty) &&
          sessionOrgId != null &&
          sessionOrgId.isNotEmpty) {
        await (_db.update(_db.trips)..where((r) => r.id.equals(t.id)))
            .write(TripsCompanion(orgId: Value(sessionOrgId)));
        final fixed = await (_db.select(_db.trips)
              ..where((r) => r.id.equals(t.id)))
            .getSingleOrNull();
        if (fixed != null) {
          t = fixed;
          repaired++;
          SmsService.note('$tag: stamped missing org_id on ${t.id}');
        }
      }
      try {
        await _supabase.pushTrip(t);
        pushed++;
      } catch (e) {
        failed++;
        // Record what the client believed about its own session at the moment
        // of failure. A 42501 can mean the row's org is wrong, or that the
        // request carried no user JWT at all — in which case auth.jwt()->>
        // 'email' is null, current_user_org_id() returns null, and the tenant
        // policy denies while the restrictive retailer policy still passes.
        // These look identical from the server, so capture the difference here.
        String who = 'no-session';
        try {
          final sess = Supabase.instance.client.auth.currentSession;
          final u = Supabase.instance.client.auth.currentUser;
          who = sess == null
              ? 'no-session'
              : 'session email=${u?.email ?? "?"} expired=${sess.isExpired}';
        } catch (_) {}
        SmsService.note(
            '$tag: pushTrip FAILED ${t.id} trip.org=${t.orgId ?? "NULL"} '
            'session.org=${sessionOrgId ?? "NULL"} $who — $e');
        print('$tag pushTrip FAILED for ${t.id}: $e');
      }
    }
    SmsService.note(
        '$tag: trips pushed=$pushed adopted-server-close=$adopted repaired=$repaired failed=$failed');
  }

  @override
  SyncStatus build() {
    _onlineSub = ref
        .read(connectivityServiceProvider)
        .watchOnline()
        .listen(_onConnectivityChanged);

    _retryTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      flushPending();
      _checkIdleRoute();
    });

    // Re-plan the idle alarms the moment a trip or visit is written, not only
    // on the next tick: a rep can mark a visit and close the app straight away.
    _idleSubs.add(_db
        .tableUpdates(TableUpdateQuery.onTable(_db.visits))
        .listen((_) => _checkIdleRoute()));
    _idleSubs.add(_db
        .tableUpdates(TableUpdateQuery.onTable(_db.trips))
        .listen((_) => _checkIdleRoute()));
    Future.microtask(_checkIdleRoute);

    ref.onDispose(() {
      for (final s in _idleSubs) {
        s.cancel();
      }
      _idleSubs.clear();
      _retryTimer?.cancel();
      _onlineSub?.cancel();
    });

    Future.microtask(_refreshCounts);

    return const SyncStatus(
      state: SyncState.synced,
      pendingCount: 0,
      rejectedCount: 0,
    );
  }

  void _onConnectivityChanged(bool online) {
    _currentlyOnline = online;
    SmsService.note('sync: connectivity -> ${online ? "online" : "offline"}');
    if (online) {
      flushPending();
    } else {
      state = state.copyWith(state: SyncState.offline);
    }
  }

  Future<void> _refreshCounts() async {
    final pending = await (_db.select(_db.visits)
          ..where((v) => v.syncStatus.equals('pending')))
        .get();
    final rejected = await (_db.select(_db.visits)
          ..where((v) => v.syncStatus.equals('rejected')))
        .get();
    final pendingCustomers = await (_db.select(_db.customers)
          ..where((c) => c.syncStatus.equals('pending')))
        .get();
    // Surveyor intel rows were previously NOT counted, so a device with
    // 100 stranded audits showed "Synced / Pending 0". Count them.
    final pendingSpot = await (_db.select(_db.competitorSpottings)
          ..where((s) => s.syncStatus.equals('pending')))
        .get();
    final pendingAudit = await (_db.select(_db.placementAudits)
          ..where((p) => p.syncStatus.equals('pending')))
        .get();

    SyncState s;
    if (!_currentlyOnline) {
      s = SyncState.offline;
    } else if (rejected.isNotEmpty) {
      s = SyncState.error;
    } else if (pending.isNotEmpty ||
        pendingCustomers.isNotEmpty ||
        pendingSpot.isNotEmpty ||
        pendingAudit.isNotEmpty) {
      s = SyncState.syncing;
    } else {
      s = SyncState.synced;
    }

    state = state.copyWith(
      state: s,
      pendingCount: pending.length +
          pendingCustomers.length +
          pendingSpot.length +
          pendingAudit.length,
      rejectedCount: rejected.length,
    );
  }

  Future<void> pushAll(String? orgId) async {
    if (StorekeeperGuard.active) return;
    if (!_currentlyOnline) return;
    if (_flushing) return;
    _flushing = true;
    state = state.copyWith(state: SyncState.syncing);
    try {
      // The organisation and its users are NOT re-sent from the phone any
      // more: the phone's stored copy is old and was overwriting the server
      // (an org rename reverted; a user's new role or name put back). Both are
      // edited on the web only; the phone just reads them.

      // Only push customers that actually changed. Pushing the entire local
      // customer table row-by-row on every login / manual sync was the cause
      // of multi-minute syncs — thousands of sequential round-trips to flush
      // a single real edit. Pending-only mirrors the visits / deliveryStops
      // loops below and _pushPendingCustomers(); the backlog still self-heals
      // because any dirty row is 'pending'.
      final customers = orgId == null
          ? await (_db.select(_db.customers)
                ..where((c) => c.syncStatus.equals('pending')))
              .get()
          : await (_db.select(_db.customers)
                ..where((c) =>
                    c.orgId.equals(orgId) & c.syncStatus.equals('pending')))
              .get();
      for (final c in customers) {
        try {
          await _supabase.pushCustomer(c);
          await (_db.update(_db.customers)..where((t) => t.id.equals(c.id)))
              .write(const CustomersCompanion(syncStatus: Value('synced')));
        } catch (e) {
          print('pushCustomer FAILED: $e');
        }
      }

      await _pushPendingFieldOrders();

      // Routes, route stops and route assignments are NOT re-sent here any
      // more. The server owns them: re-sending the phone's stored copy put
      // back customers / salespeople an admin had removed on the web. Route
      // edits made on the phone are sent at the moment they are saved
      // (SalespersonRepository.createRoute / updateRoute / assignments).

      final trips = orgId == null
          ? await _db.select(_db.trips).get()
          : await (_db.select(_db.trips)..where((t) => t.orgId.equals(orgId)))
              .get();
      await _pushTripsRespectingServerClose(trips, tag: 'pushAll');
      await _pushFreeVisits(); // visits marked without a customer (their trip is on the server now)

      // Shop lists in bulk, per trip (was one request per row: slow, and the
      // rows after a failure were simply lost until the next login).
      final tripStops = await _db.select(_db.tripStops).get();
      final byTrip = <String, List<TripStopsData>>{};
      for (final s in tripStops) {
        (byTrip[s.tripId] ??= []).add(s);
      }
      final tripIdsHere = {for (final t in trips) t.id};
      for (final e in byTrip.entries) {
        if (!tripIdsHere.contains(e.key)) continue; // other orgs' trips
        try {
          await _supabase.pushTripStops(e.value);
          await TripStopsSynced.mark(e.key);
        } catch (err) {
          print('pushTripStops FAILED (${e.key}): $err');
        }
      }

      final visits = await (_db.select(_db.visits)
            ..where((v) => v.syncStatus.equals('pending')))
          .get();
      for (final v in visits) {
        try {
          await _supabase.pushVisit(v);
          await (_db.update(_db.visits)..where((t) => t.id.equals(v.id)))
              .write(const VisitsCompanion(syncStatus: Value('synced')));

          // Same post-push SMS hook as flushPending — covers the case where
          // pushAll syncs leftover offline visits at login (e.g. after the OS
          // killed the backgrounded app and the user reopened it).
          SmsService.note(
              'pushAll: visit ${v.id} pushed (amount=${v.amount}, cust=${v.customerId})');
          if (v.amount > 0) {
            Future.microtask(() async {
              try {
                final customer = await (_db.select(_db.customers)
                      ..where((c) => c.id.equals(v.customerId)))
                    .getSingleOrNull();
                if (customer == null) {
                  SmsService.note(
                      'pushAll: visit ${v.id} customer NOT in local db → SMS skipped');
                  return;
                }
                await ref.read(smsServiceProvider).sendVisitSms(
                      customerPhone: customer.phone,
                      customerName: customer.shopName,
                      amount: v.amount,
                      receiptNo: v.receiptNumber ?? '',
                      salespersonName: v.userName,
                      visitId: v.id,
                    );
              } catch (e) {
                SmsService.note('pushAll: visit ${v.id} SMS threw — $e');
                print('post-sync SMS failed for visit ${v.id}: $e');
              }
            });
          } else {
            SmsService.note('pushAll: visit ${v.id} amount 0 → no SMS');
          }
        } catch (e) {
          print('pushAll pushVisit FAILED for visit ${v.id}: $e');
        }
      }

      // Deliveries are NOT bulk re-sent either: a stored copy could undo a
      // dispatcher's change on the web (cancel / re-assign). The driver's own
      // changes are sent when made, and again with any pending stop below.

      final deliveryStops = await (_db.select(_db.deliveryStops)
            ..where((s) => s.syncStatus.equals('pending')))
          .get();
      for (final stop in deliveryStops) {
        try {
          await _supabase.pushDeliveryStop(stop);
          await (_db.update(_db.deliveryStops)
                ..where((t) => t.id.equals(stop.id)))
              .write(const DeliveryStopsCompanion(syncStatus: Value('synced')));

          // Same post-push SMS hook as flushPending. Covers the OS-kill
          // scenario: app killed in background, user reopens, login fires
          // pushAll, leftover offline stops sync and SMS goes out here.
          if ((stop.cashReceived ?? 0) > 0) {
            Future.microtask(() async {
              try {
                final customer = await (_db.select(_db.customers)
                      ..where((c) => c.id.equals(stop.customerId)))
                    .getSingleOrNull();
                if (customer == null || customer.phone.isEmpty) return;
                final delivery = await (_db.select(_db.deliveries)
                      ..where((d) => d.id.equals(stop.deliveryId)))
                    .getSingleOrNull();
                await ref.read(smsServiceProvider).sendDeliverySms(
                      customerPhone: customer.phone,
                      customerName: stop.customerName,
                      amount: stop.cashReceived ?? 0,
                      driverName: delivery?.driverName ?? '',
                    );
              } catch (e) {
                print('post-sync delivery SMS failed for ${stop.id}: $e');
              }
            });
          }
        } catch (e) {
          print('pushAll pushDeliveryStop FAILED for ${stop.id}: $e');
        }
      }

      try {
        await StopOrder.pushWaiting(_db, _supabase.pushStopSequence);
      } catch (_) {}

      await _pushIntelligencePending();

      state = state.copyWith(
        state: SyncState.synced,
        lastSyncedAt: DateTime.now(),
      );
    } catch (_) {
      // Non-fatal
    } finally {
      _flushing = false;
      await _refreshCounts();
    }
  }

  /// Free-route visits with no customer, and their place names. Best-effort;
  /// whatever fails stays pending and goes with the next sync.
  Future<void> _pushFreeVisits() async {
    try {
      final org = ref.read(orgIdProvider);
      await FreeVisits.pushPending(
          _db, (r) => _supabase.pushFreeVisit(r, orgId: org));
      await FreeVisits.fillPlaces(
          _db,
          (lat, lng) =>
              ref.read(nominatimClientProvider).reverseGeocode(lat, lng));
      await FreeVisits.pushPlaces(_db, _supabase.pushFreeVisitPlace);
    } catch (e) {
      print('pushFreeVisits FAILED: $e');
    }
  }

  Future<void> flushPending() async {
    if (StorekeeperGuard.active) return;
    print('FLUSH: entry online=$_currentlyOnline flushing=$_flushing');
    if (!_currentlyOnline) {
      print('FLUSH: BAIL — offline');
      // Visible in the debug screen: a device that bails here every cycle
      // never uploads anything all day, which looks identical (from the
      // server) to a rep who simply didn't work.
      SmsService.note('sync: BAIL — connectivity reports offline');
      return;
    }
    // Surface a dead server session — the one failure mode that lets a
    // device work all day while RLS rejects every upload.
    var sessionDead = false;
    try {
      final auth = Supabase.instance.client.auth;
      var s = auth.currentSession;
      if (s == null || s.isExpired) {
        try {
          s = (await auth.refreshSession()).session;
        } on AuthRetryableFetchException {
          // server unreachable — not a dead session; keep going exactly as before
        } on AuthException {
          s = null;
        } catch (_) {}
        if (s == null) {
          sessionDead = true;
          SmsService.note(
              'sync: SUPABASE SESSION DEAD — sign out and sign in again');
        }
      }
    } catch (_) {}
    // With no session every request goes out as the public anon user and is
    // refused (42501 / 401). The 30-second timer used to re-send every recent
    // trip and shop list that way, over and over. Send nothing until the user
    // signs in again; the queue stays on the phone and drains after login.
    if (sessionDead) {
      print('FLUSH: BAIL — no Supabase session, nothing sent until sign-in');
      return;
    }
    if (_flushing) {
      print('FLUSH: BAIL — already flushing');
      return;
    }
    _flushing = true;
    try {
      // PRIORITY: push intel data BEFORE the customer/visits/deliveries
      // push loops, which may iterate over thousands of pending rows and
      // retry every one on DNS failure with no backoff. Without this,
      // intel data would never get a turn under network flakiness.
      print('FLUSH: pushing intel first (priority)');
      try {
        await _pushIntelligencePending();
        print('FLUSH: intel priority push completed');
      } catch (e) {
        print('FLUSH: intel priority push failed: $e');
      }

      await _refreshCounts();
      if (!_currentlyOnline) return;

      // The order a driver gave to a job's pending stops, if it has not reached the server yet:
      // only the sequence column is sent (never the whole row, so no customer SMS fires again).
      try {
        await StopOrder.pushWaiting(_db, _supabase.pushStopSequence);
      } catch (_) {}

      // A waiting SOS and vehicle-issue reports (sent when there was no signal).
      try {
        await SosService.flush(_db);
        await VehicleIssues.flush(_db);
      } catch (_) {}

      // Push locally-edited customers (location capture, create, update, active
      // toggle) before visits. Mirrors the visit dirty-flag pattern so customer
      // edits drain automatically on reconnect / timer / kick, not only on the
      // manual sync button.
      await _pushPendingCustomers();
      if (!_currentlyOnline) return;

      await _pushPendingFieldOrders();
      if (!_currentlyOnline) return;

      final pending = await (_db.select(_db.visits)
            ..where((v) => v.syncStatus.equals('pending')))
          .get();
      SmsService.note(
          'flushPending: ${pending.length} pending visit(s) to push');

      // Re-push recent trips on EVERY cycle, before the pending-visits check.
      //
      // createTrip pushes best-effort inside a bare catch, and trips carry no
      // syncStatus flag — so a push that failed at route-start leaves a local
      // row indistinguishable from a synced one. Previously the only in-day
      // retry lived below the `pending.isEmpty` early return and only covered
      // trips referenced by a pending visit, so a device with no pending
      // visits never retried its trip: the rep stayed invisible in live
      // monitoring and their collections went unaggregated until the next
      // login ran pushAll. pushTrip is an upsert, so re-pushing an
      // already-present trip is a harmless no-op. Scoped to the last 2 days
      // so this stays a couple of rows, not the device's whole history.
      try {
        // Scoped to the signed-in org. An admin device holds other orgs'
        // trips too, and pushing those is refused by the `Tenant scoped` RLS
        // policy (42501), so an unscoped re-push failed on every cycle.
        final orgId = ref.read(orgIdProvider);
        final cutoff = DateTime.now().subtract(const Duration(days: 2));
        final localTrips = orgId == null
            ? await _db.select(_db.trips).get()
            : await (_db.select(_db.trips)..where((t) => t.orgId.equals(orgId)))
                .get();
        final recentTrips =
            localTrips.where((t) => t.startedAt.isAfter(cutoff)).toList();
        await _pushTripsRespectingServerClose(recentTrips, tag: 'flushPending');
        // A trip's shop list that never fully reached the server (signal
        // dropped at route start): re-send it whole until confirmed.
        for (final t in recentTrips) {
          if (await TripStopsSynced.isSynced(t.id)) continue;
          try {
            final stops = await (_db.select(_db.tripStops)
                  ..where((s) => s.tripId.equals(t.id)))
                .get();
            if (stops.isNotEmpty) await _supabase.pushTripStops(stops);
            await TripStopsSynced.mark(t.id);
          } catch (e) {
            SmsService.note('sync: trip ${t.id} shop list not sent yet — $e');
          }
        }
      } catch (e) {
        SmsService.note('sync: recent-trip re-push block threw — $e');
      }

      // Visits marked on the Free Route without a customer: their trip was just
      // re-pushed above.
      await _pushFreeVisits();

      if (pending.isEmpty) {
        await _refreshCounts();
        return;
      }

      state = state.copyWith(state: SyncState.syncing);

      // Push parent trips first. Visits FK to trips on the server, so each
      // trip must exist there before its child visits can be inserted.
      // Without this, offline-created visits fail with a 23503 FK error
      // until pushAll runs (login / manual Retry).
      final tripIds = pending
          .map((v) => v.tripId)
          .whereType<String>()
          .where((id) => id.isNotEmpty)
          .toSet();
      if (tripIds.isNotEmpty) {
        final trips = await (_db.select(_db.trips)
              ..where((t) => t.id.isIn(tripIds.toList())))
            .get();
        await _pushTripsRespectingServerClose(trips,
            tag: 'flushPending-parent');
        final tripStops = await (_db.select(_db.tripStops)
              ..where((s) => s.tripId.isIn(tripIds.toList())))
            .get();
        try {
          await _supabase.pushTripStops(tripStops);
        } catch (e) {
          print('flushPending pushTripStops FAILED: $e');
        }
      }

      for (final v in pending) {
        try {
          await _supabase.pushVisit(v);
          await (_db.update(_db.visits)..where((t) => t.id.equals(v.id)))
              .write(const VisitsCompanion(syncStatus: Value('synced')));
          state = state.copyWith(lastSyncedAt: DateTime.now());

          // Fire SMS post-push (fire-and-forget) so offline-created visits also
          // notify the customer. Mirrors the original microtask pattern from
          // trip_controller. Gated on amount > 0, same as before.
          SmsService.note(
              'visit ${v.id} pushed (amount=${v.amount}, cust=${v.customerId})');
          if (v.amount > 0) {
            Future.microtask(() async {
              try {
                final customer = await (_db.select(_db.customers)
                      ..where((c) => c.id.equals(v.customerId)))
                    .getSingleOrNull();
                if (customer == null) {
                  SmsService.note(
                      'visit ${v.id}: customer ${v.customerId} NOT in local db → SMS skipped');
                  return;
                }
                await ref.read(smsServiceProvider).sendVisitSms(
                      customerPhone: customer.phone,
                      customerName: customer.shopName,
                      amount: v.amount,
                      receiptNo: v.receiptNumber ?? '',
                      salespersonName: v.userName,
                      visitId: v.id,
                    );
              } catch (e) {
                SmsService.note('visit ${v.id}: SMS call threw — $e');
                print('post-sync SMS failed for visit ${v.id}: $e');
              }
            });
          } else {
            SmsService.note('visit ${v.id}: amount is 0 → no SMS');
          }
        } catch (e, st) {
          // ignore: avoid_print
          print('pushVisit FAILED for visit ${v.id}: $e');
          await _captureThrottled('sync_1', e, st);
        }
      }

      // === DELIVERY STOPS === same shape as visits: pending stops + parent
      // deliveries (FK), then push stop, mark synced, fire SMS post-push.
      final pendingStops = await (_db.select(_db.deliveryStops)
            ..where((s) => s.syncStatus.equals('pending')))
          .get();
      if (pendingStops.isNotEmpty) {
        final deliveryIds = pendingStops
            .map((s) => s.deliveryId)
            .where((id) => id.isNotEmpty)
            .toSet();
        if (deliveryIds.isNotEmpty) {
          final deliveries = await (_db.select(_db.deliveries)
                ..where((d) => d.id.isIn(deliveryIds.toList())))
              .get();
          for (final d in deliveries) {
            try {
              await _supabase.pushDelivery(d);
            } catch (e) {
              print('flushPending pushDelivery FAILED for ${d.id}: $e');
            }
          }
        }

        for (final stop in pendingStops) {
          try {
            await _supabase.pushDeliveryStop(stop);
            await (_db.update(_db.deliveryStops)
                  ..where((t) => t.id.equals(stop.id)))
                .write(
                    const DeliveryStopsCompanion(syncStatus: Value('synced')));
            state = state.copyWith(lastSyncedAt: DateTime.now());

            // SMS — only when cash collected (same rule as visit amount > 0).
            if ((stop.cashReceived ?? 0) > 0) {
              Future.microtask(() async {
                try {
                  final customer = await (_db.select(_db.customers)
                        ..where((c) => c.id.equals(stop.customerId)))
                      .getSingleOrNull();
                  if (customer == null || customer.phone.isEmpty) return;
                  final delivery = await (_db.select(_db.deliveries)
                        ..where((d) => d.id.equals(stop.deliveryId)))
                      .getSingleOrNull();
                  await ref.read(smsServiceProvider).sendDeliverySms(
                        customerPhone: customer.phone,
                        customerName: stop.customerName,
                        amount: stop.cashReceived ?? 0,
                        driverName: delivery?.driverName ?? '',
                      );
                } catch (e) {
                  print('post-sync delivery SMS failed for ${stop.id}: $e');
                }
              });
            }
          } catch (e, st) {
            print('pushDeliveryStop FAILED for ${stop.id}: $e');
            await _captureThrottled('sync_2', e, st);
          }
        }
      }

      print('FLUSH: about to push intel');
      await _pushIntelligencePending();
      print('FLUSH: intel push returned, refreshing counts');

      await _refreshCounts();
    } catch (e, st) {
      print('FLUSH: SWALLOWED EXCEPTION: $e');
      print('FLUSH: stack: $st');
      // Try intel push even if visits/deliveries broke earlier
      try {
        await _pushIntelligencePending();
        print('FLUSH: intel push completed after outer exception');
      } catch (e2) {
        print('FLUSH: intel push ALSO failed after outer exception: $e2');
      }
    } finally {
      _flushing = false;
    }
  }

  void noteNewPendingVisit() {
    _refreshCounts();
    flushPending();
  }

  /// Kick an immediate flush after a customer write (location / create / update
  /// / active toggle). Online → pushes the change now; offline → flushPending
  /// bails and it drains on reconnect via the connectivity listener.
  void noteCustomerChanged() {
    _refreshCounts();
    flushPending();
  }

  /// Push locally-edited customers (sync_status = 'pending') and mark them
  /// synced. Called from flushPending, so it fires on reconnect, on the 30s
  /// retry, and on a noteCustomerChanged() kick.
  Future<void> _pushPendingCustomers() async {
    final pending = await (_db.select(_db.customers)
          ..where((c) => c.syncStatus.equals('pending')))
        .get();
    if (pending.isEmpty) return;
    state = state.copyWith(state: SyncState.syncing);
    for (final c in pending) {
      try {
        await _supabase.pushCustomer(c);
        await (_db.update(_db.customers)..where((t) => t.id.equals(c.id)))
            .write(const CustomersCompanion(syncStatus: Value('synced')));
        state = state.copyWith(lastSyncedAt: DateTime.now());
      } catch (e, st) {
        print('pushCustomer FAILED for ${c.id}: $e');
        await _captureThrottled('sync_3', e, st);
      }
    }
  }

  /// Push locally-captured field orders (parent first, then its items),
  /// marking each row synced on success. Mirrors the customer/visit pattern
  /// so offline-taken orders drain on reconnect / timer / kick.
  Future<void> _pushPendingFieldOrders() async {
    final orders = await (_db.select(_db.fieldOrders)
          ..where((o) => o.syncStatus.equals('pending')))
        .get();
    if (orders.isEmpty) return;
    state = state.copyWith(state: SyncState.syncing);
    for (final o in orders) {
      try {
        await _supabase.pushFieldOrder(o);
        // Push this order's items (push all its items; they share the parent's
        // sync lifecycle — mark them synced alongside the parent).
        final items = await (_db.select(_db.fieldOrderItems)
              ..where((i) => i.fieldOrderId.equals(o.id)))
            .get();
        for (final it in items) {
          await _supabase.pushFieldOrderItem(it);
          await (_db.update(_db.fieldOrderItems)
                ..where((t) => t.id.equals(it.id)))
              .write(
                  const FieldOrderItemsCompanion(syncStatus: Value('synced')));
        }
        await (_db.update(_db.fieldOrders)..where((t) => t.id.equals(o.id)))
            .write(const FieldOrdersCompanion(syncStatus: Value('synced')));
        state = state.copyWith(lastSyncedAt: DateTime.now());
      } catch (e, st) {
        print('pushFieldOrder FAILED for ${o.id}: $e');
        await _captureThrottled('sync_4', e, st);
      }
    }
  }

  /// Manual refresh — pushes pending writes AND pulls fresh route_assignments
  /// for the current user. Wired to the "Retry now" button on the sync
  /// status chip. Targeted pull avoids dragging down all trips/visits.
  Future<void> refreshNow({String? orgId, String? userId}) async {
    if (StorekeeperGuard.active) return;
    state = state.copyWith(state: SyncState.syncing);
    try {
      if (orgId != null) {
        await pushAll(orgId);
      } else {
        await flushPending();
      }
      if (userId != null) {
        try {
          await ref
              .read(supabasePullServiceProvider)
              .pullRouteAssignmentsForUser(userId);
        } catch (e) {
          print('refreshNow pull failed: $e');
        }
      }
    } finally {
      await _refreshCounts();
      state = state.copyWith(
        state: _currentlyOnline ? SyncState.synced : SyncState.offline,
        lastSyncedAt: DateTime.now(),
      );
    }
  }

  /// Push pending Intelligence rows (competitor_spotting + placement_audit).
  /// No parent-FK chain to worry about — customers/products/categories are
  /// reference data managed via web admin and already exist on the server
  /// before any surveyor entry can reference them.
  ///
  /// Batched: one survey of N products creates N placement_audit rows, so a
  /// single Supabase insert beats N round-trips when reconnecting after a
  /// long offline stretch.
  Future<void> _pushIntelligencePending() async {
    print('INTEL PUSH: entered');
    // Competitor spotting
    final pendingSpottings = await (_db.select(_db.competitorSpottings)
          ..where((cs) => cs.syncStatus.equals('pending')))
        .get();
    print('INTEL PUSH: pending competitor_spotting=${pendingSpottings.length}');
    if (pendingSpottings.isNotEmpty) {
      try {
        final payload = pendingSpottings
            .map((cs) => {
                  'id': cs.id,
                  'org_id': cs.orgId,
                  'customer_id': cs.customerId,
                  'category_id': cs.categoryId,
                  'brand_name': cs.brandName,
                  'price': cs.price,
                  'specs': cs.specs,
                  'surveyed_by_user_id': cs.surveyedByUserId,
                  'surveyed_at': cs.surveyedAt.toUtc().toIso8601String(),
                  'created_at': cs.createdAt.toUtc().toIso8601String(),
                })
            .toList();
        await Supabase.instance.client
            .from('competitor_spotting')
            .upsert(payload);
        final ids = pendingSpottings.map((cs) => cs.id).toList();
        await (_db.update(_db.competitorSpottings)
              ..where((t) => t.id.isIn(ids)))
            .write(const CompetitorSpottingsCompanion(
                syncStatus: Value('synced')));
        state = state.copyWith(lastSyncedAt: DateTime.now());
        print('Pushed ${pendingSpottings.length} competitor_spotting rows');
      } catch (e, st) {
        print('pushCompetitorSpotting batch FAILED: $e');
        SmsService.note('sync: competitor_spotting push FAILED — $e');
        await _captureThrottled('sync_5', e, st);
      }
    }

    // Placement audit
    final pendingAudits = await (_db.select(_db.placementAudits)
          ..where((pa) => pa.syncStatus.equals('pending')))
        .get();
    print('INTEL PUSH: pending placement_audit=${pendingAudits.length}');
    if (pendingAudits.isNotEmpty) {
      try {
        final payload = pendingAudits
            .map((pa) => {
                  'id': pa.id,
                  'org_id': pa.orgId,
                  'customer_id': pa.customerId,
                  'product_id': pa.productId,
                  'is_present': pa.isPresent,
                  'surveyed_by_user_id': pa.surveyedByUserId,
                  'surveyed_at': pa.surveyedAt.toUtc().toIso8601String(),
                  'created_at': pa.createdAt.toUtc().toIso8601String(),
                })
            .toList();
        await Supabase.instance.client.from('placement_audit').upsert(payload);
        final ids = pendingAudits.map((pa) => pa.id).toList();
        await (_db.update(_db.placementAudits)..where((t) => t.id.isIn(ids)))
            .write(const PlacementAuditsCompanion(syncStatus: Value('synced')));
        state = state.copyWith(lastSyncedAt: DateTime.now());
        print('Pushed ${pendingAudits.length} placement_audit rows');
      } catch (e, st) {
        print('pushPlacementAudit batch FAILED: $e');
        SmsService.note('sync: placement_audit push FAILED — $e');
        await _captureThrottled('sync_6', e, st);
      }
    }

    // Auditor: send survey audits saved while offline.
    try {
      await SurveyAuditService(_db).flush();
    } catch (e) {
      print('survey audit flush failed: $e');
    }
    // Surveyor: send survey locations saved while offline.
    try {
      await SurveyLocationService(_db).flush();
    } catch (e) {
      print('survey location flush failed: $e');
    }
  }
}

final syncControllerProvider =
    NotifierProvider<SyncController, SyncStatus>(SyncController.new);
