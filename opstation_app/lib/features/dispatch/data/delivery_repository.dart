import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/app_database.dart';
import '../../../core/utils/delivery_locations.dart';
import '../../../core/utils/stop_order.dart';
import '../../../core/supabase/supabase_sync_service.dart';
import '../../../core/database/app_database_provider.dart';
import '../../auth/providers/auth_controller.dart';
import '../../reports/services/nominatim_client.dart';
import '../models/delivery.dart';

/// Describes one stop when building or editing a delivery. The ID is
/// optional — repo generates one for new stops, reuses existing for
/// edits.
class DeliveryStopInput {
  final String? id;
  final String customerId;
  final String customerCode;
  final String customerName;
  final String itemDescription;
  final int amount;
  final PaymentType paymentType;
  final String? doId;

  const DeliveryStopInput({
    this.id,
    required this.customerId,
    required this.customerCode,
    required this.customerName,
    required this.itemDescription,
    required this.amount,
    required this.paymentType,
    this.doId,
  });
}

class DeliveryRepository {
  final AppDatabase _db;
  final String? _orgId;
  final SupabaseSyncService? _sync;

  /// Looks up the name of a place (the phone's lookup, which retries and has Google as a back-up).
  final Future<String?> Function(double lat, double lng)? _placeNamer;
  DeliveryRepository(this._db, {String? orgId, SupabaseSyncService? sync, Future<String?> Function(double lat, double lng)? placeNamer})
      : _orgId = orgId,
        _sync = sync,
        _placeNamer = placeNamer;

  String _newDeliveryId() => _newId('del');
  String _newStopId() => _newId('stp');

  String _newId(String prefix) {
    final rng = Random();
    final ts = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    final rand = rng.nextInt(1 << 32).toRadixString(36).padLeft(6, '0');
    return '${prefix}_${ts}_$rand';
  }

  /// Helper: pushes the current state of a delivery row to Supabase.
  /// Best-effort; local state is the source of truth so any push failure
  /// just gets retried by the periodic sync. Without this call, the
  /// driver's "complete delivery" / "cancel" / "auto-complete" flows
  /// updated only the local DB, leaving Supabase forever in the prior
  /// status — which then re-hydrated on the next login as still-active.
  /// Sends to the server without making the driver wait for the network: the phone is the
  /// source of truth, and a push that did not get through is repeated by the periodic sync and
  /// by the refresh (which sends a job that is ahead of the server's copy again).
  void _inBackground(Future<void> Function() job) {
    unawaited(job().catchError((_) {}));
  }

  Future<void> _pushDeliveryById(String id) async {
    final sync = _sync;
    if (sync == null) return;
    try {
      final row = await (_db.select(_db.deliveries)
            ..where((t) => t.id.equals(id)))
          .getSingleOrNull();
      if (row != null) await sync.pushDelivery(row);
    } catch (_) {}
  }

  Future<void> _pushDeliveryStopsForDelivery(String deliveryId) async {
    final sync = _sync;
    if (sync == null) return;
    try {
      final stops = await (_db.select(_db.deliveryStops)
            ..where((t) => t.deliveryId.equals(deliveryId)))
          .get();
      for (final s in stops) {
        await sync.pushDeliveryStop(s);
      }
    } catch (_) {}
  }

  // ---- Creation ---------------------------------------------------------

  /// Creates a new delivery in DRAFT status with the given stops.
  /// Driver can be null (unassigned). Returns the full hydrated delivery.
  Future<Delivery> createDraft({
    String? driverId,
    String? driverName,
    String? driverRole,
    required String createdBy,
    required String createdByName,
    required String createdByRole,
    String? notes,
    required List<DeliveryStopInput> stops,
  }) async {
    final id = _newDeliveryId();
    final now = DateTime.now();
    await _db.transaction(() async {
      await _db.into(_db.deliveries).insert(DeliveriesCompanion(
            id: Value(id),
            driverId: Value(driverId),
            driverName: Value(driverName),
            driverRole: Value(driverRole),
            createdBy: Value(createdBy),
            createdByName: Value(createdByName),
            createdByRole: Value(createdByRole),
            createdAt: Value(now),
            status: const Value('draft'),
            notes: Value(notes),
            orgId: Value(_orgId),
          ));
      for (int i = 0; i < stops.length; i++) {
        final s = stops[i];
        await _db.into(_db.deliveryStops).insert(DeliveryStopsCompanion(
              id: Value(s.id ?? _newStopId()),
              deliveryId: Value(id),
              customerId: Value(s.customerId),
              customerCode: Value(s.customerCode),
              customerName: Value(s.customerName),
              sequence: Value(i),
              itemDescription: Value(s.itemDescription),
              amount: Value(s.amount),
              paymentType: Value(s.paymentType.wire),
              doId: Value(s.doId),
              status: const Value('pending'),
            ));
      }
    });
    await _pushDeliveryById(id);
    await _pushDeliveryStopsForDelivery(id);
    return (await byId(id))!;
  }

  // ---- Read -------------------------------------------------------------

  Future<Delivery?> byId(String id) async {
    final row = await (_db.select(_db.deliveries)
          ..where((t) => t.id.equals(id)))
        .getSingleOrNull();
    if (row == null) return null;
    final stops = await _stopsFor(id);
    return Delivery.fromRow(row, stops);
  }

  Future<List<DeliveryStop>> _stopsFor(String deliveryId) async {
    final rows = await (_db.select(_db.deliveryStops)
          ..where((t) => t.deliveryId.equals(deliveryId))
          ..orderBy([(t) => OrderingTerm.asc(t.sequence)]))
        .get();
    return [for (final r in rows) DeliveryStop.fromRow(r)];
  }

  /// Returns all deliveries matching the filters, newest first. Nulls
  /// mean "no filter."
  Future<List<Delivery>> list({
    Set<DeliveryStatus>? statuses,
    String? driverId,
    DateTime? from,
    DateTime? to,
  }) async {
    var q = _db.select(_db.deliveries)
      ..orderBy([(t) => OrderingTerm.desc(t.createdAt)]);
    if (statuses != null && statuses.isNotEmpty) {
      q.where((t) => t.status.isIn(statuses.map((s) => s.wire).toList()));
    }
    if (driverId != null) q.where((t) => t.driverId.equals(driverId));
    if (from != null) q.where((t) => t.createdAt.isBiggerOrEqualValue(from));
    if (to != null) q.where((t) => t.createdAt.isSmallerThanValue(to));
    if (_orgId != null) {
      q.where((t) => t.orgId.isNull() | t.orgId.equals(_orgId!));
    }
    final rows = await q.get();
    final out = <Delivery>[];
    for (final r in rows) {
      out.add(Delivery.fromRow(r, await _stopsFor(r.id)));
    }
    return out;
  }

  /// Reactive version of [list]: emits a fresh list whenever the deliveries
  /// table changes locally (e.g. after a pull writes a newly-assigned row).
  /// Powers the driver home's auto-load so a new job appears without a manual
  /// refresh. Note: re-emits on `deliveries` row changes; a stop-only edit
  /// that doesn't touch the parent row won't retrigger (acceptable — an
  /// assignment always writes the deliveries row).
  Stream<List<Delivery>> watchList({
    Set<DeliveryStatus>? statuses,
    String? driverId,
    DateTime? from,
    DateTime? to,
  }) {
    var q = _db.select(_db.deliveries)
      ..orderBy([(t) => OrderingTerm.desc(t.createdAt)]);
    if (statuses != null && statuses.isNotEmpty) {
      q.where((t) => t.status.isIn(statuses.map((s) => s.wire).toList()));
    }
    if (driverId != null) q.where((t) => t.driverId.equals(driverId));
    if (from != null) q.where((t) => t.createdAt.isBiggerOrEqualValue(from));
    if (to != null) q.where((t) => t.createdAt.isSmallerThanValue(to));
    if (_orgId != null) {
      q.where((t) => t.orgId.isNull() | t.orgId.equals(_orgId!));
    }
    return q.watch().asyncMap((rows) async {
      final out = <Delivery>[];
      for (final r in rows) {
        out.add(Delivery.fromRow(r, await _stopsFor(r.id)));
      }
      return out;
    });
  }

  // ---- Edit (drafts and assigned only) ---------------------------------

  /// Replaces the driver + notes + stops on an existing delivery.
  /// Stops are replaced in full (simpler than diffing). Only legal when
  /// the delivery is in draft or assigned status; once in_progress we
  /// freeze the shape.
  Future<Delivery> updateDelivery({
    required String id,
    String? driverId,
    String? driverName,
    String? driverRole,
    String? notes,
    required List<DeliveryStopInput> stops,
  }) async {
    final existing = await byId(id);
    if (existing == null) {
      throw StateError('Delivery $id not found');
    }
    if (existing.status != DeliveryStatus.draft &&
        existing.status != DeliveryStatus.assigned) {
      throw StateError(
          'Cannot edit a delivery in status ${existing.status.label}');
    }
    await _db.transaction(() async {
      await (_db.update(_db.deliveries)..where((t) => t.id.equals(id))).write(
        DeliveriesCompanion(
          driverId: Value(driverId),
          driverName: Value(driverName),
          driverRole: Value(driverRole),
          notes: Value(notes),
        ),
      );
      // Replace stops wholesale.
      await (_db.delete(_db.deliveryStops)
            ..where((t) => t.deliveryId.equals(id)))
          .go();
      for (int i = 0; i < stops.length; i++) {
        final s = stops[i];
        await _db.into(_db.deliveryStops).insert(DeliveryStopsCompanion(
              id: Value(s.id ?? _newStopId()),
              deliveryId: Value(id),
              customerId: Value(s.customerId),
              customerCode: Value(s.customerCode),
              customerName: Value(s.customerName),
              sequence: Value(i),
              itemDescription: Value(s.itemDescription),
              amount: Value(s.amount),
              paymentType: Value(s.paymentType.wire),
              doId: Value(s.doId),
              status: const Value('pending'),
            ));
      }
    });
    await _pushDeliveryById(id);
    await _pushDeliveryStopsForDelivery(id);
    return (await byId(id))!;
  }

  // ---- Status transitions ----------------------------------------------

  /// Flips a draft to 'assigned'. Requires a driver to be set.
  Future<void> assign(String id) async {
    final existing = await byId(id);
    if (existing == null) return;
    if (existing.driverId == null) {
      throw StateError('Cannot assign: no driver set');
    }
    if (existing.status != DeliveryStatus.draft) {
      throw StateError(
          'Cannot assign: delivery is already ${existing.status.label}');
    }
    await (_db.update(_db.deliveries)..where((t) => t.id.equals(id))).write(
      const DeliveriesCompanion(status: Value('assigned')),
    );
    await _pushDeliveryById(id);
  }

  /// Reverts an assigned delivery back to draft (unassign / re-edit).
  Future<void> unassign(String id) async {
    final existing = await byId(id);
    if (existing == null) return;
    if (existing.status != DeliveryStatus.assigned) {
      throw StateError(
          'Cannot unassign: delivery is ${existing.status.label}');
    }
    await (_db.update(_db.deliveries)..where((t) => t.id.equals(id))).write(
      const DeliveriesCompanion(status: Value('draft')),
    );
    await _pushDeliveryById(id);
  }

  /// Cancels a delivery. Allowed from draft, assigned, or in_progress.
  /// Completed deliveries can't be cancelled.
  Future<void> cancel(String id) async {
    final existing = await byId(id);
    if (existing == null) return;
    if (existing.status == DeliveryStatus.completed) {
      throw StateError('Cannot cancel a completed delivery');
    }
    await (_db.update(_db.deliveries)..where((t) => t.id.equals(id))).write(
      DeliveriesCompanion(
        status: const Value('cancelled'),
        completedAt: Value(DateTime.now()),
      ),
    );
    await _pushDeliveryById(id);
  }

  /// Hard-delete a draft. Only permitted while in draft — assigned or
  /// later should be cancelled, not deleted, so the record persists for
  /// audit.
  Future<void> deleteDraft(String id) async {
    final existing = await byId(id);
    if (existing == null) return;
    if (existing.status != DeliveryStatus.draft) {
      throw StateError(
          'Only drafts can be deleted; this is ${existing.status.label}. Cancel it instead.');
    }
    await _db.transaction(() async {
      await (_db.delete(_db.deliveryStops)
            ..where((t) => t.deliveryId.equals(id)))
          .go();
      await (_db.delete(_db.deliveries)..where((t) => t.id.equals(id))).go();
    });
  }

  // ---- Driver-side execution (slice 6b) --------------------------------

  /// Flips an assigned delivery to `in_progress` and stamps `startedAt`.
  /// Throws if the delivery is not currently `assigned`, or if the
  /// driver already has another delivery in progress (business rule:
  /// one active delivery per driver).
  Future<void> startDelivery({
    required String id,
    required String driverId,
    double? lat, // where the driver is when he starts
    double? lng,
    double? accuracy,
  }) async {
    final d = await byId(id);
    if (d == null) throw StateError('Delivery not found');
    if (d.driverId != driverId) {
      throw StateError('Not your delivery');
    }
    if (d.status != DeliveryStatus.assigned) {
      throw StateError(
          'Cannot start: delivery is ${d.status.label}');
    }
    // Enforce the single-active-delivery rule.
    final others = await list(
      statuses: {DeliveryStatus.inProgress},
      driverId: driverId,
    );
    if (others.isNotEmpty) {
      throw StateError(
          'You already have a delivery in progress. Complete it before starting another.');
    }
    await (_db.update(_db.deliveries)..where((t) => t.id.equals(id))).write(
      DeliveriesCompanion(
        status: const Value('in_progress'),
        startedAt: Value(DateTime.now()),
      ),
    );
    _inBackground(() => _pushDeliveryById(id));
    await _recordLocation(id, isStart: true, lat: lat, lng: lng, accuracy: accuracy);
  }

  /// Keeps the start point of a job (taken a moment after it started, so starting is instant).
  Future<void> recordStart(String id, {double? lat, double? lng, double? accuracy}) =>
      _recordLocation(id, isStart: true, lat: lat, lng: lng, accuracy: accuracy);

  /// Keeps the return location of a job (taken a moment after it ended, so ending is instant).
  Future<void> recordEnd(String id, {double? lat, double? lng, double? accuracy}) =>
      _recordLocation(id, isStart: false, lat: lat, lng: lng, accuracy: accuracy);

  // ---- Driver free route ----------------------------------------------------------

  /// The driver starts a free route: a job of his own with no stops yet, already in progress.
  /// He marks the places he goes to as he goes ([addFreeVisit]) and ends it with the slide
  /// to end ([endDelivery]) — so its summary is the driver's own report (stops, distance of
  /// every leg, the way back). One job at a time: when a free route is already running it is
  /// returned instead of a second one; another running job blocks it.
  Future<Delivery> startFreeRoute({
    required String driverId,
    required String driverName,
    required String driverRole,
    double? lat,
    double? lng,
    double? accuracy,
  }) async {
    final running = await list(statuses: {DeliveryStatus.inProgress}, driverId: driverId);
    for (final r in running) {
      if (r.isFreeRoute) return r;
    }
    if (running.isNotEmpty) {
      throw StateError('You have a job in progress. Finish it first, then start a free route.');
    }
    final id = _newDeliveryId();
    final now = DateTime.now();
    await _db.into(_db.deliveries).insert(DeliveriesCompanion(
          id: Value(id),
          driverId: Value(driverId),
          driverName: Value(driverName),
          driverRole: Value(driverRole),
          createdBy: Value(driverId),
          createdByName: Value(driverName),
          createdByRole: Value(driverRole),
          createdAt: Value(now),
          startedAt: Value(now),
          status: const Value('in_progress'),
          orgId: Value(_orgId),
          jobType: const Value('free'),
        ));
    _inBackground(() => _pushDeliveryById(id));
    await _recordLocation(id, isStart: true, lat: lat, lng: lng, accuracy: accuracy);
    return (await byId(id))!;
  }

  /// Marks a place on a running free route: the GPS point is the visit, with the picture
  /// taken there ([photoRemotePath], already queued for upload). The place name follows
  /// later ([renameStop]).
  Future<DeliveryStop> addFreeVisit({
    required String deliveryId,
    required double lat,
    required double lng,
    double? accuracy,
    String? photoRemotePath,
    String? name,
  }) async {
    final d = await byId(deliveryId);
    if (d == null) throw StateError('Route not found');
    if (d.status != DeliveryStatus.inProgress) throw StateError('This route is not running any more');
    final seq = d.stops.length;
    final stopId = _newStopId();
    await _db.into(_db.deliveryStops).insert(DeliveryStopsCompanion(
          id: Value(stopId),
          deliveryId: Value(deliveryId),
          customerId: const Value(''), // no customer: sent to the server as null
          customerCode: const Value(''),
          customerName: Value((name ?? '').trim().isEmpty ? 'Visit ${seq + 1}' : name!.trim()),
          stopType: const Value('visit'),
          sequence: Value(seq),
          itemDescription: const Value(''),
          amount: const Value(0),
          paymentType: Value(PaymentType.notRequired.wire),
          status: const Value('delivered'),
          deliveredAt: Value(DateTime.now()),
          capturedLat: Value(lat),
          capturedLng: Value(lng),
          verification: const Value('verified'), // the phone's GPS point is the visit
          photoPathsJson: Value(jsonEncode(photoRemotePath == null ? const <String>[] : [photoRemotePath])),
          syncStatus: const Value('pending'),
        ));
    // Saved on the phone: the driver is not made to wait for the network. The send is repeated by the
    // periodic sync if it does not get through.
    _inBackground(() => _pushStopById(stopId));
    return (await byId(deliveryId))!.stops.firstWhere((s) => s.id == stopId);
  }

  /// Gives a free-route visit the name of its place (looked up after it was marked).
  Future<void> renameStop(String stopId, String name) async {
    final n = name.trim();
    if (n.isEmpty) return;
    await (_db.update(_db.deliveryStops)..where((t) => t.id.equals(stopId))).write(
      DeliveryStopsCompanion(customerName: Value(n), syncStatus: const Value('pending')),
    );
    _inBackground(() => _pushStopById(stopId));
  }

  /// Sends one stop; once the server has it, it is marked synced (otherwise the periodic
  /// sync sends it later).
  Future<void> _pushStopById(String stopId) async {
    final sync = _sync;
    if (sync == null) return;
    try {
      final row = await (_db.select(_db.deliveryStops)..where((t) => t.id.equals(stopId))).getSingleOrNull();
      if (row == null) return;
      await sync.pushDeliveryStop(row);
      await (_db.update(_db.deliveryStops)..where((t) => t.id.equals(stopId)))
          .write(const DeliveryStopsCompanion(syncStatus: Value('synced')));
    } catch (_) {}
  }

  /// Keeps the start (or return) point of a job, here and on the server. Best effort: a
  /// missing GPS fix or a server without the columns never stops the job.
  Future<void> _recordLocation(String id, {required bool isStart, double? lat, double? lng, double? accuracy}) async {
    if (lat == null || lng == null) return;
    try {
      await DeliveryLocations.save(_db, id, isStart: isStart, lat: lat, lng: lng, accuracy: accuracy);
      final sync = _sync;
      if (sync != null) {
        final cur = await DeliveryLocations.read(_db, id);
        _inBackground(() => sync.pushDeliveryLocations(id, DeliveryLocations.serverColumns(cur.start, cur.end)));
      }
      // The place name, looked up once and kept with the point (and sent to the server), so a report
      // never has to wait for a lookup: "Johar Town, Lahore" instead of only coordinates.
      final namer = _placeNamer;
      if (namer != null) {
        _inBackground(() async {
          final name = await namer(lat, lng);
          if (name == null || name.trim().isEmpty) return;
          await DeliveryLocations.saveName(_db, id, isStart: isStart, name: name, lat: lat, lng: lng);
          if (sync != null) {
            final cur = await DeliveryLocations.read(_db, id);
            await sync.pushDeliveryLocations(id, DeliveryLocations.serverColumns(cur.start, cur.end));
          }
        });
      }
    } catch (_) {}
  }

  /// The driver ends the job once every stop is settled (slide to end). The point he is
  /// at is the return location, so the report can count the way back. Also repairs a job
  /// whose stops were all done but which still shows as assigned (its start was lost):
  /// it is taken to have started with its first stop.
  Future<void> endDelivery({
    required String deliveryId,
    double? lat,
    double? lng,
    double? accuracy,
  }) async {
    final d = await byId(deliveryId);
    if (d == null) throw StateError('Delivery not found');
    if (d.status != DeliveryStatus.assigned && d.status != DeliveryStatus.inProgress) {
      throw StateError('Cannot end: delivery is ${d.status.label}');
    }
    if (d.pendingCount > 0) {
      throw StateError('${d.pendingCount} stop${d.pendingCount == 1 ? ' is' : 's are'} still pending');
    }
    final now = DateTime.now();
    DateTime? started = d.startedAt;
    if (started == null) {
      for (final s in d.stops) {
        final t = s.deliveredAt;
        if (t != null && (started == null || t.isBefore(started))) started = t;
      }
      started ??= now;
    }
    await (_db.update(_db.deliveries)..where((t) => t.id.equals(deliveryId))).write(
      DeliveriesCompanion(
        status: const Value('completed'),
        startedAt: Value(started),
        completedAt: Value(now),
      ),
    );
    _inBackground(() => _pushDeliveryById(deliveryId));
    await _recordLocation(deliveryId, isStart: false, lat: lat, lng: lng, accuracy: accuracy);
  }

  /// Marks a single stop as delivered. Auto-completes the parent
  /// delivery if every stop is now settled. Pass [cashReceived] to
  /// record the actual cash collected (may differ from dispatched
  /// amount); null for credit stops.
  Future<void> markStopDelivered({
    required String stopId,
    required int? cashReceived,
    double? lat,
    double? lng,
    int? distanceMeters,
    List<String> photoPaths = const [],
  }) async {
    final now = DateTime.now();
    final stopRow = await (_db.select(_db.deliveryStops)
          ..where((t) => t.id.equals(stopId)))
        .getSingleOrNull();
    if (stopRow == null) throw StateError('Stop not found');

    final verification = await _classifyVerification(
      lat: lat,
      lng: lng,
      distanceMeters: distanceMeters,
    );

    await _db.transaction(() async {
      await (_db.update(_db.deliveryStops)
            ..where((t) => t.id.equals(stopId)))
          .write(
        DeliveryStopsCompanion(
          status: const Value('delivered'),
          deliveredAt: Value(now),
          cashReceived: Value(cashReceived),
          capturedLat: Value(lat),
          capturedLng: Value(lng),
          distanceMeters: Value(distanceMeters),
          verification: Value(verification.wire),
          photoPathsJson: Value(jsonEncode(photoPaths)),
          failureReason: const Value(null),
          syncStatus: const Value('pending'),
        ),
      );
      await _maybeAutoComplete(stopRow.deliveryId);
    });
    // Push outside the transaction. We push the delivery row in case
    // _maybeAutoComplete flipped it to 'completed', and the stop row
    // because its status/verification/photo paths changed.
    // Sent in the background: the driver must not wait for the network. When the phone has no
    // signal the stop stays 'pending' and the periodic sync sends it later.
    _inBackground(() async {
      await _pushDeliveryById(stopRow.deliveryId);
      await _pushStopById(stopId);
    });
  }

  /// Marks a single stop as failed with a reason.
  Future<void> markStopFailed({
    required String stopId,
    required String reason,
    double? lat,
    double? lng,
    int? distanceMeters,
    List<String> photoPaths = const [],
  }) async {
    final stopRow = await (_db.select(_db.deliveryStops)
          ..where((t) => t.id.equals(stopId)))
        .getSingleOrNull();
    if (stopRow == null) throw StateError('Stop not found');

    final verification = await _classifyVerification(
      lat: lat,
      lng: lng,
      distanceMeters: distanceMeters,
    );

    await _db.transaction(() async {
      await (_db.update(_db.deliveryStops)
            ..where((t) => t.id.equals(stopId)))
          .write(
        DeliveryStopsCompanion(
          status: const Value('failed'),
          failureReason: Value(reason),
          deliveredAt: Value(DateTime.now()),
          capturedLat: Value(lat),
          capturedLng: Value(lng),
          distanceMeters: Value(distanceMeters),
          verification: Value(verification.wire),
          photoPathsJson: Value(jsonEncode(photoPaths)),
          cashReceived: const Value(null),
          syncStatus: const Value('pending'),
        ),
      );
      await _maybeAutoComplete(stopRow.deliveryId);
    });
    _inBackground(() async {
      await _pushDeliveryById(stopRow.deliveryId);
      await _pushStopById(stopId);
    });
  }

  /// Classifies the GPS capture at a stop against the org's geofence
  /// radius. Matches the salesperson visit-verification logic exactly
  /// so drivers and salespersons share the same semantic ("verified"
  /// means the same thing for both roles, which admin reports depend
  /// on).
  ///
  /// - verified    : GPS available AND distance <= geofence radius
  /// - outside     : GPS available AND distance > geofence radius
  /// - no_location : no GPS fix (permission denied, timeout) OR
  ///                 customer has no saved location (distance null)
  Future<DeliveryStopVerification> _classifyVerification({
    required double? lat,
    required double? lng,
    required int? distanceMeters,
  }) async {
    if (lat == null || lng == null || distanceMeters == null) {
      return DeliveryStopVerification.noLocation;
    }
    // Reads the same org.geofenceRadiusMeters config the admin settings
    // screen writes. Default 100m matches the default in OrgSettings.
    final raw = await _db.getConfig('org.geofenceRadiusMeters');
    final radius = int.tryParse(raw ?? '') ?? 100;
    return distanceMeters <= radius
        ? DeliveryStopVerification.verified
        : DeliveryStopVerification.outside;
  }

  /// If all stops for [deliveryId] are settled (delivered or failed)
  /// and the delivery is currently in_progress, auto-flip it to
  /// completed. Called inside the stop-update transactions.
  Future<void> _maybeAutoComplete(String deliveryId) async {
    // A job is no longer closed silently when its last stop is settled: the driver
    // ends it with "Slide to end job", which is where the return location is taken
    // (see [endDelivery]). Kept so the stop updates above stay as they were.
  }

  /// Driver manually closes a delivery before every stop is settled.
  /// Any stops still `pending` get marked `failed` with reason
  /// 'Delivery closed early by driver'. The delivery flips to
  /// completed with `completedAt` stamped.
  Future<void> completeEarly({
    required String deliveryId,
    double? lat, // the return location
    double? lng,
    double? accuracy,
  }) async {
    final d = await byId(deliveryId);
    if (d == null) throw StateError('Delivery not found');
    if (d.status != DeliveryStatus.inProgress) {
      throw StateError(
          'Cannot complete: delivery is ${d.status.label}');
    }
    final now = DateTime.now();
    await _db.transaction(() async {
      for (final s in d.stops) {
        if (s.status != DeliveryStopStatus.pending) continue;
        await (_db.update(_db.deliveryStops)
              ..where((t) => t.id.equals(s.id)))
            .write(
          DeliveryStopsCompanion(
            status: const Value('failed'),
            failureReason:
                const Value('Delivery closed early by driver'),
            deliveredAt: Value(now),
          ),
        );
      }
      await (_db.update(_db.deliveries)
            ..where((t) => t.id.equals(deliveryId)))
          .write(
        DeliveriesCompanion(
          status: const Value('completed'),
          completedAt: Value(now),
        ),
      );
    });
    // Push outside the transaction. Pushes the delivery row (now
    // completed) and each stop (some flipped to failed).
    _inBackground(() async {
      await _pushDeliveryById(deliveryId);
      await _pushDeliveryStopsForDelivery(deliveryId);
    });
    await _recordLocation(deliveryId, isStart: false, lat: lat, lng: lng, accuracy: accuracy);
  }

  /// The driver's own order for the PENDING stops of a job. [pendingIdsInOrder] lists every pending
  /// stop of the job, first to last as the driver wants them. They share out the sequence values the
  /// pending stops already hold (so finished stops, whose rows are never touched, keep their places).
  /// One local transaction; the server is told in the background, only the sequence column of the
  /// changed stops (see [StopOrder]). Works offline and never waits for the network.
  /// Returns false when nothing needed to change.
  Future<bool> saveStopOrder(String deliveryId, List<String> pendingIdsInOrder) async {
    final rows = await (_db.select(_db.deliveryStops)
          ..where((t) => t.deliveryId.equals(deliveryId) & t.status.equals('pending'))
          ..orderBy([(t) => OrderingTerm.asc(t.sequence)]))
        .get();
    if (rows.length != pendingIdsInOrder.length ||
        !rows.map((r) => r.id).toSet().containsAll(pendingIdsInOrder)) {
      throw StateError('The stops changed while you were ordering them. Open the order again.');
    }
    var values = [for (final r in rows) r.sequence]..sort();
    // Equal values cannot say who comes first: number them from the lowest instead.
    if (values.toSet().length != values.length) {
      values = [for (var i = 0; i < values.length; i++) values.first + i];
    }
    final current = {for (final r in rows) r.id: r.sequence};
    final changed = <String, int>{};
    for (var i = 0; i < pendingIdsInOrder.length; i++) {
      final id = pendingIdsInOrder[i];
      if (current[id] != values[i]) changed[id] = values[i];
    }
    if (changed.isEmpty) return false;
    await _db.transaction(() async {
      for (final e in changed.entries) {
        // sync_status is NOT touched: that queue sends whole rows (and fires the customer SMS).
        await (_db.update(_db.deliveryStops)..where((t) => t.id.equals(e.key)))
            .write(DeliveryStopsCompanion(sequence: Value(e.value)));
      }
      await StopOrder.put(_db, deliveryId, changed);
    });
    final sync = _sync;
    if (sync != null) {
      _inBackground(() => StopOrder.pushWaiting(_db, sync.pushStopSequence));
    }
    return true;
  }

  /// Returns the one delivery currently in progress for [driverId], or
  /// null. Used by driver home to decide whether to nudge "resume"
  /// instead of "start" on other assigned deliveries.
  Future<Delivery?> activeForDriver(String driverId) async {
    final rows = await list(
      statuses: {DeliveryStatus.inProgress},
      driverId: driverId,
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// Reactive version of [activeForDriver].
  Stream<Delivery?> watchActiveForDriver(String driverId) {
    return watchList(
      statuses: {DeliveryStatus.inProgress},
      driverId: driverId,
    ).map((rows) => rows.isEmpty ? null : rows.first);
  }
}

final deliveryRepositoryProvider = Provider<DeliveryRepository>((ref) {
  final db = ref.watch(appDatabaseProvider);
  final orgId = ref.watch(orgIdProvider);
  final sync = ref.watch(supabaseSyncServiceProvider);
  final nomi = ref.watch(nominatimClientProvider);
  return DeliveryRepository(db, orgId: orgId, sync: sync, placeNamer: nomi.reverseGeocode);
});