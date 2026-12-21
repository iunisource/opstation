import 'dart:async';
import 'dart:convert';
import 'dart:html' as html;
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/format/time_format.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/visit_outcome.dart';
import '../../../core/widgets/map_tiles.dart';
import '../../auth/auth_controller.dart';

// ── Look ────────────────────────────────────────────────────────────────

const _cOrder = Color(0xFF16A34A); // visited, order taken
const _cNoOrder = Color(0xFFF59E0B); // visited, no order
const _cPlanned = Color(0xFF94A3B8); // planned, not visited yet
const _cOutside = Color(0xFFEA580C);
const _cNotVerified = Color(0xFFDC2626);
const _cSkipped = Color(0xFF64748B);

/// One colour per salesperson (never green, amber or red, which belong to visit results).
const _spPalette = <Color>[
  Color(0xFF2563EB), Color(0xFFDB2777), Color(0xFF7C3AED), Color(0xFF0891B2),
  Color(0xFF1E3A8A), Color(0xFFBE185D), Color(0xFF6366F1), Color(0xFF0EA5E9),
  Color(0xFFA21CAF), Color(0xFF475569), Color(0xFF0369A1), Color(0xFF7E22CE),
];

const _groupPalette = <Color>[
  Color(0xFF2F6FED), Color(0xFFEF4444), Color(0xFF16A34A), Color(0xFFF59E0B),
  Color(0xFF9333EA), Color(0xFF0891B2), Color(0xFFDB2777), Color(0xFF65A30D),
  Color(0xFF7C3AED), Color(0xFFEA580C), Color(0xFF0D9488), Color(0xFF334155),
];
const _noGroupColor = Color(0xFF94A3B8);

enum _Reason { outside, notVerified, skipped, rapid }

const _cRapid = Color(0xFF7C3AED);
Color _reasonColor(_Reason r) => r == _Reason.outside ? _cOutside : (r == _Reason.skipped ? _cSkipped : (r == _Reason.rapid ? _cRapid : _cNotVerified));
String _reasonLabel(_Reason r) => r == _Reason.outside ? 'Outside the shop' : (r == _Reason.skipped ? 'Skipped' : (r == _Reason.rapid ? 'Too fast' : 'Not verified'));

enum _St { onRoute, notStarted, closed }

// ── Data ────────────────────────────────────────────────────────────────

class _Shop {
  final String id, name, code, group;
  final LatLng p;
  const _Shop(this.id, this.name, this.code, this.group, this.p);
}

class _Sp {
  final String id, name;
  final Color color;
  const _Sp(this.id, this.name, this.color);
  String get initials {
    final w = name.trim().split(RegExp(r'\s+')).where((e) => e.isNotEmpty).toList();
    if (w.isEmpty) return '?';
    if (w.length == 1) return w.first.substring(0, 1).toUpperCase();
    return (w.first.substring(0, 1) + w.last.substring(0, 1)).toUpperCase();
  }
  String get first => name.trim().split(RegExp(r'\s+')).first;
}

class _Trip {
  final String id, userId, routeId, routeName;
  final LatLng? start, end;
  final DateTime? startedAt, endedAt;
  const _Trip(this.id, this.userId, this.routeId, this.routeName, this.start, this.end, this.startedAt, this.endedAt);
}

class _Vis {
  final String id, tripId, userId, customerId, status, notes, skipReason;
  final DateTime? at;
  final LatLng? p;
  final double? dist;
  final num amount;
  const _Vis(this.id, this.tripId, this.userId, this.customerId, this.status, this.at, this.p, this.dist, this.amount, this.notes, this.skipReason);
}

class _Flag {
  final _Vis v;
  final _Reason reason;
  final String detail;
  const _Flag(this.v, this.reason, this.detail);
}

/// One stop in a salesperson's day, with its result in words.
class _Stop {
  final _Vis v;
  final String shop, result;
  final Color color;
  const _Stop(this.v, this.shop, this.result, this.color);
}

class _Card {
  final _Sp sp;
  _St status = _St.notStarted;
  String routeName = '';
  DateTime? lastSeen, startedAt, endedAt;
  LatLng? lastPos;
  final Set<String> planned = {}, visited = {};
  int orders = 0;
  double amount = 0, km = 0;
  final List<_Flag> flags = [];
  final List<_Stop> stops = [];
  final List<(LatLng, DateTime)> path = [];
  _Card(this.sp);
  int get plannedVisited => visited.where(planned.contains).length;
}

/// A shop on the map with its state for the day.
class _Pin {
  final _Shop shop;
  final int state; // 0 planned, 1 visited no order, 2 order taken, 3 to check
  final _Reason? reason;
  final Set<String> owners;
  const _Pin(this.shop, this.state, this.reason, this.owners);
}

class LiveMapScreen extends ConsumerStatefulWidget {
  /// Opens with this trip (route run) picked. Push-notification deep link: /live-map?trip=<trip id>.
  final String? tripId;
  const LiveMapScreen({super.key, this.tripId});
  @override
  ConsumerState<LiveMapScreen> createState() => _LiveMapScreenState();
}

class _LiveMapScreenState extends ConsumerState<LiveMapScreen> {
  final _mapController = MapController();
  final _hm = DateFormat('h:mm a');

  // data
  bool _loading = true;
  String? _error;
  int _loadSeq = 0;
  DateTime _day = _todayDate();
  DateTime? _updated;
  final Map<String, _Shop> _shops = {};
  final Map<String, Color> _groupColors = {};
  List<_Sp> _sps = [];
  List<_Trip> _trips = [];
  List<_Vis> _visits = [];
  final Map<String, DateTime> _synced = {}; // visit id -> when the server received it (if the column is available)
  final Map<String, double> _orderAmt = {}; // 'user|customer' -> amount
  final Map<String, int> _orderCnt = {};
  final Map<String, String> _routeNames = {};
  final Map<String, List<String>> _assigned = {}; // user -> route ids
  final Map<String, List<String>> _routeShops = {}; // route -> customer ids
  double _radiusM = 100;

  // filters
  String? _fRoute, _fUser, _fGroup;
  bool _byGroup = true; // colour shops by: false = visit result, true = main group (default while All groups is selected)
  bool _full = false; // map-only (full screen) mode
  bool _exploded = false; // show every shop on its own, no number circles
  int _refreshSec = 60; // live update frequency (Admin: Live map settings); 0 = off
  DateTime _lastAuto = DateTime.now();
  int _tick = 0;
  StreamSubscription<html.Event>? _fsSub;

  // derived
  List<_Card> _cards = [];
  List<_Pin> _pins = [];
  List<String> _routeOpts = [], _groupOpts = [];
  int _tPlanned = 0, _tVisited = 0, _tOrders = 0, _tOut = 0, _tTrips = 0, _tClosed = 0, _tSpsWithRoute = 0;
  double _tAmount = 0;
  List<_Flag> _allFlags = [];

  // ui
  int _tab = 0; // 0 team, 1 to check
  _Reason? _chip;
  String? _selUser;
  bool _showTracks = true, _showRouteShops = true, _showOther = false;
  bool _onlySel = false; // only the selected salesperson's (route's) shops
  double _zoom = 11;
  _Pin? _cardPin;
  _Flag? _cardFlag;
  final _searchCtrl = TextEditingController();

  // replay
  Timer? _playTimer;
  bool _playing = false;
  double _playT = 0;
  double _speed = 1;
  static const _playSeconds = 30.0;

  Timer? _poll, _debounce;
  RealtimeChannel? _channel;
  String? _pendingTrip;

  static DateTime _todayDate() {
    final n = DateTime.now();
    return DateTime(n.year, n.month, n.day);
  }

  bool get _isToday => _day == _todayDate();
  String get _dayStartIso => _day.toUtc().toIso8601String();
  String get _dayEndIso => _day.add(const Duration(days: 1)).toUtc().toIso8601String();
  static double? _num(dynamic v) => v == null ? null : (v is num ? v.toDouble() : double.tryParse('$v'));
  static LatLng? _pt(Map t, String lat, String lng) {
    final a = _num(t[lat]), b = _num(t[lng]);
    if (a == null || b == null || (a == 0 && b == 0)) return null;
    return LatLng(a, b);
  }

  static DateTime? _ts(dynamic v) => v == null ? null : DateTime.tryParse('$v')?.toLocal();
  String _t(DateTime? d) => d == null ? '' : DateFormat(orgTime('h:mm a')).format(d);
  String _money(num v) => 'Rs ${NumberFormat('#,##0').format(v)}';

  @override
  void initState() {
    super.initState();
    _pendingTrip = (widget.tripId ?? '').isEmpty ? null : widget.tripId;
    _boot();
    _subscribe();
    _fsSub = html.document.onFullscreenChange.listen((_) {
      if (html.document.fullscreenElement == null && _full && mounted) setState(() => _full = false);
    });
    _loadFreq();
    _poll = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!mounted) return;
      _tick++;
      if (_tick % 12 == 0) _loadFreq(); // pick up a changed setting within a minute
      if (_refreshSec <= 0 || !_isToday || _loading || html.document.hidden == true) return;
      if (DateTime.now().difference(_lastAuto).inSeconds >= _refreshSec) {
        _lastAuto = DateTime.now();
        _load(quiet: true);
      }
    });
  }

  @override
  void didUpdateWidget(covariant LiveMapScreen old) {
    super.didUpdateWidget(old);
    final id = widget.tripId;
    if (id != old.tripId && (id ?? '').isNotEmpty) {
      _pendingTrip = id;
      _boot();
    }
  }

  @override
  void dispose() {
    _fsSub?.cancel();
    _poll?.cancel();
    _debounce?.cancel();
    _playTimer?.cancel();
    _channel?.unsubscribe();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadFreq() async {
    try {
      final orgId = ref.read(currentUserProvider)?.orgId;
      if (orgId == null) return;
      final r = await Supabase.instance.client.from('app_config').select('value')
          .eq('org_id', orgId).eq('key', 'live_map.refresh_seconds').limit(1);
      final n = int.tryParse((r as List).isEmpty ? '' : '${r.first['value']}');
      if (n != null && n >= 0) _refreshSec = n;
    } catch (_) {}
  }

  void _subscribe() {
    _channel = Supabase.instance.client
        .channel('livemap_realtime')
        .onPostgresChanges(event: PostgresChangeEvent.insert, schema: 'public', table: 'visits', callback: (_) => _scheduleReload())
        .onPostgresChanges(event: PostgresChangeEvent.all, schema: 'public', table: 'trips', callback: (_) => _scheduleReload())
        .subscribe();
  }

  void _scheduleReload() {
    _debounce?.cancel();
    if (!_isToday) return;
    _debounce = Timer(const Duration(milliseconds: 800), () {
      if (mounted && _isToday && html.document.hidden != true) _load(quiet: true);
    });
  }

  /// A deep link opens on the day of that route run.
  Future<void> _boot() async {
    final id = _pendingTrip;
    if (id != null) {
      try {
        final t = await Supabase.instance.client.from('trips').select('started_at').eq('id', id).maybeSingle();
        final d = _ts(t?['started_at']);
        if (d != null) _day = DateTime(d.year, d.month, d.day);
      } catch (_) {}
    }
    await _load();
  }

  // ── Loading ───────────────────────────────────────────────────────────

  Future<List<Map<String, dynamic>>> _paged(Future Function(int a, int b) page) async {
    final out = <Map<String, dynamic>>[];
    for (var from = 0; from < 200000; from += 1000) {
      final r = await page(from, from + 999) as List;
      for (final e in r) { out.add(Map<String, dynamic>.from(e as Map)); }
      if (r.length < 1000) break;
    }
    return out;
  }

  List<List<T>> _chunks<T>(List<T> l, int n) => [for (var i = 0; i < l.length; i += n) l.sublist(i, math.min(i + n, l.length))];

  Future<void> _load({bool quiet = false}) async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) return;
    final seq = ++_loadSeq;
    if (!quiet) setState(() { _loading = true; _error = null; });
    try {
      final c = Supabase.instance.client;
      final users = await c.from('users').select('id, name, role').eq('org_id', orgId).or('role.is.null,role.neq.retailer');
      final sps = [
        for (final u in users as List)
          if (u['role'] == 'salesperson') u
      ]..sort((a, b) => '${a['id']}'.compareTo('${b['id']}'));
      final spList = <_Sp>[
        for (var i = 0; i < sps.length; i++) _Sp('${sps[i]['id']}', '${sps[i]['name'] ?? ''}', _spPalette[i % _spPalette.length])
      ];
      final ids = [for (final s in spList) s.id];

      // Shops (slim: id, name, code, group, location): loaded once and kept.
      if (_shops.isEmpty) {
        final rows = await _paged((a, b) => c.from('customers').select('id, shop_name, code, group_name, latitude, longitude').eq('org_id', orgId).eq('is_active', true).order('id').range(a, b));
        for (final r in rows) {
          final p = _pt(r, 'latitude', 'longitude');
          if (p == null) continue;
          _shops['${r['id']}'] = _Shop('${r['id']}', '${r['shop_name'] ?? '(no name)'}', '${r['code'] ?? ''}', '${r['group_name'] ?? ''}'.trim(), p);
        }
        final groups = <String>{for (final s in _shops.values) if (s.group.isNotEmpty) s.group}.toList()..sort();
        _groupColors.clear();
        for (var i = 0; i < groups.length; i++) { _groupColors[groups[i]] = _groupPalette[i % _groupPalette.length]; }
        try {
          final gc = await c.from('app_config').select('value').eq('org_id', orgId).eq('key', 'live_map.group_colors').limit(1);
          final saved = jsonDecode((gc as List).isEmpty ? '{}' : '${gc.first['value']}');
          if (saved is Map) {
            saved.forEach((k, v) {
              final n = v is int ? v : int.tryParse('$v');
              if (n != null && _groupColors.containsKey('$k')) _groupColors['$k'] = Color(n);
            });
          }
        } catch (_) {}
        try {
          final cfg = await c.from('app_config').select('value').eq('org_id', orgId).eq('key', 'org.geofence_radius_m').maybeSingle();
          final r = double.tryParse('${cfg?['value'] ?? ''}');
          if (r != null && r > 0) _radiusM = r;
        } catch (_) {}
      }

      final tripRows = await _paged((a, b) => c.from('trips').select().eq('org_id', orgId).gte('started_at', _dayStartIso).lt('started_at', _dayEndIso).order('started_at').range(a, b));
      final trips = <_Trip>[
        for (final t in tripRows)
          if (ids.contains('${t['user_id']}'))
            _Trip('${t['id']}', '${t['user_id']}', '${t['route_id'] ?? ''}', '${t['route_name'] ?? ''}', _pt(t, 'start_lat', 'start_lng'), _pt(t, 'end_lat', 'end_lng'), _ts(t['started_at']), _ts(t['ended_at']))
      ];

      final visits = <_Vis>[];
      for (final part in _chunks(ids, 60)) {
        final rows = await _paged((a, b) => c
            .from('visits')
            .select('id, trip_id, user_id, customer_id, status, timestamp, captured_lat, captured_lng, distance_meters, amount, notes, skip_reason')
            .inFilter('user_id', part)
            .gte('timestamp', _dayStartIso)
            .lt('timestamp', _dayEndIso)
            .order('timestamp')
            .range(a, b));
        for (final v in rows) {
          visits.add(_Vis('${v['id']}', '${v['trip_id'] ?? ''}', '${v['user_id']}', '${v['customer_id'] ?? ''}', '${v['status'] ?? ''}', _ts(v['timestamp']),
              _pt(v, 'captured_lat', 'captured_lng'), _num(v['distance_meters']), (v['amount'] as num?) ?? 0, '${v['notes'] ?? ''}', '${v['skip_reason'] ?? ''}'));
        }
      }

      // When each visit reached the server (separate query: if the column is missing, the map still works).
      final synced = <String, DateTime>{};
      try {
        for (final part in _chunks(ids, 60)) {
          final rows = await _paged((a, b) => c
              .from('visits')
              .select('id, created_at')
              .inFilter('user_id', part)
              .gte('timestamp', _dayStartIso)
              .lt('timestamp', _dayEndIso)
              .order('timestamp')
              .range(a, b));
          for (final r in rows) {
            final d = _ts(r['created_at']);
            if (d != null) synced['${r['id']}'] = d;
          }
        }
      } catch (_) {}
      _synced..clear()..addAll(synced);

      // Routes: names, who is assigned, and each route's shops (the plan).
      final routeNames = <String, String>{};
      try {
        final rr = await c.from('sales_routes').select('id, name').eq('org_id', orgId);
        for (final r in rr as List) { routeNames['${r['id']}'] = '${r['name'] ?? ''}'; }
      } catch (_) {}
      final assigned = <String, List<String>>{};
      if (_day == _todayDate()) {
        try {
          for (final part in _chunks(ids, 80)) {
            final ra = await c.from('route_assignments').select('user_id, route_id').inFilter('user_id', part);
            for (final r in ra as List) { (assigned['${r['user_id']}'] ??= []).add('${r['route_id']}'); }
          }
        } catch (_) {}
      }
      final routeIds = <String>{for (final t in trips) if (t.routeId.isNotEmpty) t.routeId, for (final l in assigned.values) ...l}.toList();
      final routeShops = <String, List<String>>{};
      for (final part in _chunks(routeIds, 40)) {
        try {
          final rows = await _paged((a, b) => c.from('route_stops').select('route_id, customer_id, position').inFilter('route_id', part).order('route_id').order('position').range(a, b));
          for (final r in rows) { (routeShops['${r['route_id']}'] ??= []).add('${r['customer_id']}'); }
        } catch (_) {}
      }

      // Orders taken today, per salesperson and shop.
      final oAmt = <String, double>{}, oCnt = <String, int>{};
      try {
        final orders = await _paged((a, b) => c.from('field_orders').select('id, customer_id, salesperson_id, status').eq('org_id', orgId).gte('created_at', _dayStartIso).lt('created_at', _dayEndIso).order('id').range(a, b));
        final live = [for (final o in orders) if (o['salesperson_id'] != null && !{'cancelled', 'rejected', 'void'}.contains('${o['status']}'.toLowerCase())) o];
        final tot = <String, double>{};
        for (final part in _chunks([for (final o in live) '${o['id']}'], 100)) {
          final its = await _paged((a, b) => c.from('field_order_items').select('id, field_order_id, quantity, price_at_submit').inFilter('field_order_id', part).order('id').range(a, b));
          for (final i in its) {
            tot['${i['field_order_id']}'] = (tot['${i['field_order_id']}'] ?? 0) + (_num(i['quantity']) ?? 0) * (_num(i['price_at_submit']) ?? 0);
          }
        }
        for (final o in live) {
          final k = '${o['salesperson_id']}|${o['customer_id']}';
          oAmt[k] = (oAmt[k] ?? 0) + (tot['${o['id']}'] ?? 0);
          oCnt[k] = (oCnt[k] ?? 0) + 1;
        }
      } catch (_) {}

      if (!mounted || seq != _loadSeq) return;
      _sps = spList;
      _trips = trips;
      _visits = visits;
      _routeNames..clear()..addAll(routeNames);
      _assigned..clear()..addAll(assigned);
      _routeShops..clear()..addAll(routeShops);
      _orderAmt..clear()..addAll(oAmt);
      _orderCnt..clear()..addAll(oCnt);
      _updated = DateTime.now();
      _recompute();
      final pend = _pendingTrip;
      _pendingTrip = null;
      var pick = _selUser;
      if (pend != null) {
        for (final t in trips) { if (t.id == pend) pick = t.userId; }
      }
      setState(() {
        _loading = false;
        _selUser = pick != null && _cards.any((x) => x.sp.id == pick) ? pick : (_selUser != null && _cards.any((x) => x.sp.id == _selUser) ? _selUser : null);
      });
      if (_selUser != null && pend != null) _zoomToUser(_selUser!);
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      setState(() { _loading = false; _error = 'Could not load the map: $e'; });
    }
  }

  // ── Work out cards, tiles, pins from the loaded data ──────────────────

  bool _groupOk(String customerId) => _fGroup == null || _shops[customerId]?.group == _fGroup;

  _Reason? _reasonOf(_Vis v) {
    if (v.customerId.isEmpty) return null; // a free stop has no shop to check
    final label = visitOutcomeLabel(v.status, v.amount, hasGps: v.p != null);
    if (label == 'Outside geofence') return _Reason.outside;
    if (label == 'Skipped') return _Reason.skipped;
    if (label == 'Not verified' || label == 'No Location' || label == 'No GPS') return _Reason.notVerified;
    return null;
  }

  String _detailOf(_Vis v, _Reason r) {
    switch (r) {
      case _Reason.outside:
      case _Reason.notVerified:
        if (v.status == 'noLocation' || v.status == 'no_location') return 'This shop has no saved location, so the visit could not be checked';
        final d = v.dist;
        return d != null && d > 0 ? 'Visit saved ${d >= 1000 ? '${(d / 1000).toStringAsFixed(1)} km' : '${d.round()} m'} from the shop' : 'Visit saved away from the shop';
      case _Reason.rapid:
        return 'Marked too soon after the previous visit';
      case _Reason.skipped:
        final s = v.skipReason.trim();
        final ok = s.isNotEmpty && s != 'free' && s != 'adhoc';
        return ok ? 'Reason given: $s' : (v.notes.trim().isNotEmpty ? 'Reason given: ${v.notes.trim()}' : 'No reason given');
    }
  }

  void _recompute() {
    final spById = {for (final s in _sps) s.id: s};
    final tripsBy = <String, List<_Trip>>{};
    for (final t in _trips) { (tripsBy[t.userId] ??= []).add(t); }
    final visBy = <String, List<_Vis>>{};
    for (final v in _visits) { (visBy[v.userId] ??= []).add(v); }

    final routeOpts = <String>{};
    final cards = <_Card>[];
    final allUsers = <String>{...tripsBy.keys, ...visBy.keys, ..._assigned.keys};
    for (final uid in allUsers) {
      final sp = spById[uid];
      if (sp == null) continue;
      final trips = tripsBy[uid] ?? const <_Trip>[];
      final routes = <String>[
        for (final t in trips) if (t.routeId.isNotEmpty) t.routeId,
        if (trips.isEmpty) ...(_assigned[uid] ?? const <String>[]),
      ].toSet().toList();
      for (final r in routes) { routeOpts.add(r); }
      if (_fUser != null && _fUser != uid) continue;
      if (_fRoute != null && !routes.contains(_fRoute)) continue;
      final vis = (visBy[uid] ?? const <_Vis>[]);
      if (trips.isEmpty && vis.isEmpty && routes.isEmpty) continue;

      final cd = _Card(sp);
      final names = <String>[
        for (final r in routes) (_routeNames[r] ?? '').isNotEmpty ? _routeNames[r]! : '',
        for (final t in trips) if (t.routeName.isNotEmpty && (_routeNames[t.routeId] ?? '').isEmpty) t.routeName,
      ].where((e) => e.isNotEmpty).toSet().toList();
      cd.routeName = names.join(', ');
      final scopeRoutes = _fRoute != null ? [_fRoute!] : routes;
      for (final r in scopeRoutes) {
        for (final id in _routeShops[r] ?? const <String>[]) { if (_groupOk(id) && _shops.containsKey(id)) cd.planned.add(id); }
      }
      // status
      if (trips.isEmpty) {
        cd.status = vis.isEmpty ? _St.notStarted : _St.onRoute;
      } else if (trips.any((t) => t.endedAt == null)) {
        cd.status = _St.onRoute;
      } else {
        cd.status = _St.closed;
      }
      cd.startedAt = trips.isEmpty ? null : trips.first.startedAt;
      cd.endedAt = cd.status == _St.closed ? trips.last.endedAt : null;

      // points in time order (track, last position, distance)
      final pts = <(LatLng, DateTime)>[];
      DateTime? seen = cd.startedAt;
      for (final t in trips) {
        if (t.start != null && t.startedAt != null) pts.add((t.start!, t.startedAt!));
        if (t.end != null && t.endedAt != null) pts.add((t.end!, t.endedAt!));
        if (t.endedAt != null && (seen == null || t.endedAt!.isAfter(seen))) seen = t.endedAt;
      }
      final sorted = [...vis]..sort((a, b) => (a.at ?? DateTime(2000)).compareTo(b.at ?? DateTime(2000)));
      _Vis? prevShopVisit;
      for (final v in sorted) {
        if (!_groupOk(v.customerId) && v.customerId.isNotEmpty) continue;
        if (v.p != null && v.at != null) pts.add((v.p!, v.at!));
        if (v.at != null && (seen == null || v.at!.isAfter(seen))) seen = v.at;
        final isSkip = v.status == 'skipped';
        final shop = v.customerId.isEmpty ? 'Free stop' : (_shops[v.customerId]?.name ?? 'Shop');
        if (v.customerId.isNotEmpty && !isSkip) cd.visited.add(v.customerId);
        final key = '$uid|${v.customerId}';
        var reason = _reasonOf(v);
        String? rapidDetail;
        // Two far-apart shops marked within two minutes of each other cannot both have been visited in person.
        if (v.customerId.isNotEmpty && !isSkip) {
          final prev = prevShopVisit;
          if (reason == null && prev != null && prev.at != null && v.at != null && prev.customerId != v.customerId) {
            final a = _shops[prev.customerId]?.p, b = _shops[v.customerId]?.p;
            final gap = v.at!.difference(prev.at!).inSeconds;
            if (a != null && b != null && gap >= 0 && gap <= 120) {
              final m = const Distance().as(LengthUnit.Meter, a, b);
              if (m > 500) {
                reason = _Reason.rapid;
                rapidDetail = 'Marked ${gap < 60 ? '$gap s' : '${(gap / 60).toStringAsFixed(1)} min'} after the previous visit, but that shop is ${m >= 1000 ? '${(m / 1000).toStringAsFixed(1)} km' : '${m.round()} m'} away';
              }
            }
          }
          prevShopVisit = v;
        }
        String result;
        Color col;
        if (reason != null) {
          final f = _Flag(v, reason, rapidDetail ?? _detailOf(v, reason));
          cd.flags.add(f);
          result = '${_reasonLabel(reason)}: ${f.detail}';
          col = _reasonColor(reason);
        } else if ((_orderCnt[key] ?? 0) > 0) {
          result = 'Order ${_money(_orderAmt[key] ?? 0)}';
          col = _cOrder;
        } else {
          result = 'Visited, no order';
          col = _cNoOrder;
        }
        if (reason == null && v.amount > 0) result += ' · collected ${_money(v.amount)}';
        cd.stops.add(_Stop(v, shop, result, col));
      }
      pts.sort((a, b) => a.$2.compareTo(b.$2));
      cd.path.addAll(pts);
      cd.lastSeen = seen;
      cd.lastPos = pts.isEmpty ? null : pts.last.$1;
      for (var i = 1; i < pts.length; i++) {
        cd.km += const Distance().as(LengthUnit.Meter, pts[i - 1].$1, pts[i].$1) / 1000;
      }
      // orders by this person (only shops in the group filter)
      _orderCnt.forEach((k, n) {
        if (!k.startsWith('$uid|')) return;
        final cid = k.substring(uid.length + 1);
        if (cid.isNotEmpty && !_groupOk(cid)) return;
        cd.orders += n;
        cd.amount += _orderAmt[k] ?? 0;
      });
      cards.add(cd);
    }
    const rank = {_St.onRoute: 0, _St.notStarted: 1, _St.closed: 2};
    cards.sort((a, b) {
      final c = rank[a.status]!.compareTo(rank[b.status]!);
      return c != 0 ? c : a.sp.name.toLowerCase().compareTo(b.sp.name.toLowerCase());
    });
    _cards = cards;
    _routeOpts = routeOpts.where((r) => (_routeNames[r] ?? '').isNotEmpty).toList()..sort((a, b) => _routeNames[a]!.toLowerCase().compareTo(_routeNames[b]!.toLowerCase()));
    _groupOpts = _groupColors.keys.toList()..sort();

    _tPlanned = 0; _tVisited = 0; _tOrders = 0; _tAmount = 0; _tOut = 0; _tTrips = 0; _tClosed = 0; _tSpsWithRoute = 0;
    _allFlags = [];
    for (final cd in cards) {
      _tPlanned += cd.planned.length;
      _tVisited += cd.plannedVisited;
      _tOrders += cd.orders;
      _tAmount += cd.amount;
      if (cd.status == _St.onRoute) _tOut++;
      if (cd.status != _St.notStarted) _tSpsWithRoute++;
      _allFlags.addAll(cd.flags);
    }
    final shown = {for (final cd in cards) cd.sp.id};
    for (final t in _trips) {
      if (!shown.contains(t.userId)) continue;
      if (_fRoute != null && t.routeId != _fRoute) continue;
      _tTrips++;
      if (t.endedAt != null) _tClosed++;
    }
    _allFlags.sort((a, b) => (a.v.at ?? DateTime(2000)).compareTo(b.v.at ?? DateTime(2000)));
    _buildPins();
  }

  void _buildPins() {
    final state = <String, int>{};
    final reason = <String, _Reason>{};
    final owners = <String, Set<String>>{};
    for (final cd in _cards) {
      for (final id in cd.planned) { (owners[id] ??= {}).add(cd.sp.id); state.putIfAbsent(id, () => 0); }
      for (final s in cd.stops) {
        final id = s.v.customerId;
        if (id.isEmpty || !_shops.containsKey(id)) continue;
        (owners[id] ??= {}).add(cd.sp.id);
        final key = '${cd.sp.id}|$id';
        var st = s.v.status == 'skipped' ? 0 : ((_orderCnt[key] ?? 0) > 0 ? 2 : 1);
        final rs = _reasonOf(s.v);
        if (rs != null) { st = 3; reason[id] = rs; }
        if (st > (state[id] ?? 0)) state[id] = st;
      }
    }
    _pins = [
      for (final e in state.entries)
        if (_shops[e.key] != null) _Pin(_shops[e.key]!, e.value, reason[e.key], owners[e.key] ?? {})
    ];
  }

  // ── Actions ───────────────────────────────────────────────────────────

  void _setDay(DateTime d) {
    final nd = DateTime(d.year, d.month, d.day);
    if (nd == _day) return;
    _stopPlay();
    setState(() { _day = nd; _selUser = null; _cardPin = null; _cardFlag = null; });
    _load();
  }

  void _refilter() {
    _recompute();
    setState(() {
      if (_selUser != null && !_cards.any((c) => c.sp.id == _selUser)) _selUser = null;
    });
  }

  void _pickUser(String? id) {
    _stopPlay();
    setState(() { _selUser = id; _cardPin = null; _cardFlag = null; });
    if (id != null) { _zoomToUser(id); } else { _fitTeam(); }
  }

  void _fitPoints(List<LatLng> pts, {double pad = 70}) {
    if (pts.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      try {
        if (pts.length == 1) { _mapController.move(pts.first, 15); return; }
        final lats = pts.map((p) => p.latitude).toList()..sort();
        final lngs = pts.map((p) => p.longitude).toList()..sort();
        _mapController.fitCamera(CameraFit.bounds(bounds: LatLngBounds(LatLng(lats.first, lngs.first), LatLng(lats.last, lngs.last)), padding: EdgeInsets.all(pad)));
      } catch (_) {}
    });
  }

  void _zoomToUser(String id) {
    final cd = _cards.where((c) => c.sp.id == id).toList();
    if (cd.isEmpty) return;
    _fitPoints([for (final p in cd.first.path) p.$1]);
  }

  void _fitTeam() {
    final pts = <LatLng>[
      for (final c in _cards) ...[for (final p in c.path) p.$1],
      if (_showRouteShops) for (final p in _pins) p.shop.p,
    ];
    _fitPoints(pts);
  }

  void _focusShop(_Shop s, {_Pin? pin}) {
    setState(() { _cardFlag = null; _cardPin = pin ?? _pins.where((p) => p.shop.id == s.id).firstOrNull ?? _Pin(s, 0, null, {}); });
    _mapController.move(s.p, math.max(_zoom, 16));
  }

  void _showFlag(_Flag f) {
    _stopPlay();
    final shop = _shops[f.v.customerId];
    final at = shop?.p ?? f.v.p;
    setState(() { _cardPin = null; _cardFlag = f; _tab = 1; });
    if (at != null) _mapController.move(at, math.max(_zoom, 16));
  }

  // replay
  List<(LatLng, DateTime)> get _replayPts {
    final cd = _selCard;
    return cd == null ? const [] : cd.path;
  }

  _Card? get _selCard => _selUser == null ? null : _cards.where((c) => c.sp.id == _selUser).firstOrNull;

  (LatLng, DateTime)? _playAt(List<(LatLng, DateTime)> pts, double p) {
    if (pts.isEmpty) return null;
    if (pts.length == 1) return pts.first;
    final t0 = pts.first.$2, t1 = pts.last.$2;
    final total = t1.difference(t0).inMilliseconds;
    if (total <= 0) return pts.last;
    final now = t0.add(Duration(milliseconds: (total * p).round()));
    for (var i = 1; i < pts.length; i++) {
      if (!pts[i].$2.isBefore(now)) {
        final a = pts[i - 1], b = pts[i];
        final seg = b.$2.difference(a.$2).inMilliseconds;
        final f = seg <= 0 ? 1.0 : now.difference(a.$2).inMilliseconds / seg;
        return (LatLng(a.$1.latitude + (b.$1.latitude - a.$1.latitude) * f, a.$1.longitude + (b.$1.longitude - a.$1.longitude) * f), now);
      }
    }
    return pts.last;
  }

  void _togglePlay() {
    if (_playing) { _playTimer?.cancel(); setState(() => _playing = false); return; }
    if (_playT >= 1) _playT = 0;
    setState(() => _playing = true);
    _playTimer?.cancel();
    _playTimer = Timer.periodic(const Duration(milliseconds: 60), (tm) {
      if (!mounted || _selUser == null) { tm.cancel(); return; }
      setState(() {
        _playT = (_playT + 0.06 * _speed / _playSeconds).clamp(0.0, 1.0);
        if (_playT >= 1) { _playing = false; tm.cancel(); }
      });
    });
  }

  void _stopPlay() {
    _playTimer?.cancel();
    _playing = false;
    _playT = 0;
  }

  // ── Build ─────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return Container(
      color: AppTheme.background,
      child: LayoutBuilder(builder: (context, bc) {
        if (_full) return Padding(padding: const EdgeInsets.all(8), child: _mapColumn());
        final wide = bc.maxWidth >= 980;
        final inner = bc.maxWidth - 32;
        if (wide) {
          return Padding(
            padding: const EdgeInsets.all(16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _toolbar(),
              const SizedBox(height: 10),
              _tiles(inner, true),
              const SizedBox(height: 12),
              Expanded(
                child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  SizedBox(width: 360, child: _panel()),
                  const SizedBox(width: 12),
                  Expanded(child: _mapColumn()),
                ]),
              ),
            ]),
          );
        }
        return SingleChildScrollView(
          padding: const EdgeInsets.all(12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            _toolbar(),
            const SizedBox(height: 10),
            _tiles(bc.maxWidth - 24, false),
            const SizedBox(height: 12),
            SizedBox(height: 380, child: _panel()),
            const SizedBox(height: 12),
            SizedBox(height: 560, child: _mapColumn()),
          ]),
        );
      }),
    );
  }

  // ── Toolbar ───────────────────────────────────────────────────────────

  Widget _dd({required String label, required String? value, required List<DropdownMenuItem<String?>> items, required void Function(String?) onChanged, double width = 170}) {
    return SizedBox(
      width: width,
      child: DropdownButtonFormField<String?>(
        value: value,
        isExpanded: true,
        isDense: true,
        decoration: InputDecoration(labelText: label, isDense: true, border: const OutlineInputBorder(), contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10), filled: true, fillColor: Colors.white),
        items: items,
        onChanged: onChanged,
      ),
    );
  }

  String get _dayLabel {
    if (_isToday) return 'Today';
    if (_day == _todayDate().subtract(const Duration(days: 1))) return 'Yesterday';
    return DateFormat('EEE d MMM y').format(_day);
  }

  Widget _toolbar() {
    final canNext = _day.isBefore(_todayDate());
    return Wrap(spacing: 12, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
      const Text('Live map', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
      Row(mainAxisSize: MainAxisSize.min, children: [
        IconButton(visualDensity: VisualDensity.compact, tooltip: 'Previous day', icon: const Icon(Icons.chevron_left), onPressed: () => _setDay(_day.subtract(const Duration(days: 1)))),
        InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: () async {
            final d = await showDatePicker(context: context, initialDate: _day, firstDate: DateTime(2023), lastDate: _todayDate(), helpText: 'Show the map for');
            if (d != null) _setDay(d);
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.calendar_today_outlined, size: 14, color: AppTheme.primary),
              const SizedBox(width: 6),
              Text(_dayLabel, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
            ]),
          ),
        ),
        IconButton(visualDensity: VisualDensity.compact, tooltip: 'Next day', icon: const Icon(Icons.chevron_right), onPressed: canNext ? () => _setDay(_day.add(const Duration(days: 1))) : null),
        if (!_isToday) TextButton(onPressed: () => _setDay(_todayDate()), child: const Text('Today')),
      ]),
      _AgoBadge(live: _isToday, updated: _updated),
      _dd(
        label: 'Route',
        value: _routeOpts.contains(_fRoute) ? _fRoute : null,
        items: [const DropdownMenuItem<String?>(value: null, child: Text('All routes')), for (final r in _routeOpts) DropdownMenuItem<String?>(value: r, child: Text(_routeNames[r] ?? '', overflow: TextOverflow.ellipsis))],
        onChanged: (v) { _fRoute = v; _refilter(); },
      ),
      _dd(
        label: 'Salesperson',
        value: _sps.any((s) => s.id == _fUser) ? _fUser : null,
        items: [const DropdownMenuItem<String?>(value: null, child: Text('Everyone')), for (final s in _sps) DropdownMenuItem<String?>(value: s.id, child: Text(s.name, overflow: TextOverflow.ellipsis))],
        onChanged: (v) { _fUser = v; _refilter(); },
      ),
      _dd(
        label: 'Main group',
        value: _groupOpts.contains(_fGroup) ? _fGroup : null,
        items: [const DropdownMenuItem<String?>(value: null, child: Text('All groups')), for (final g in _groupOpts) DropdownMenuItem<String?>(value: g, child: Text(g, overflow: TextOverflow.ellipsis))],
        onChanged: (v) { _fGroup = v; _byGroup = v == null; _refilter(); },
      ),
      SizedBox(
        width: 220,
        child: Autocomplete<_Shop>(
          displayStringForOption: (s) => s.name,
          optionsBuilder: (v) {
            final q = v.text.trim().toLowerCase();
            if (q.length < 2) return const <_Shop>[];
            return _shops.values.where((s) => s.name.toLowerCase().contains(q) || s.code.toLowerCase().contains(q)).take(8);
          },
          onSelected: (s) => _focusShop(s),
          fieldViewBuilder: (ctx, ctrl, node, submit) => TextField(
            controller: ctrl,
            focusNode: node,
            decoration: const InputDecoration(hintText: 'Find a shop (name or code)', prefixIcon: Icon(Icons.search, size: 18), isDense: true, border: OutlineInputBorder(), filled: true, fillColor: Colors.white),
          ),
        ),
      ),
      Row(mainAxisSize: MainAxisSize.min, children: [
        const Text('Colour shops by: ', style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
        SegmentedButton<bool>(
          showSelectedIcon: false,
          style: const ButtonStyle(visualDensity: VisualDensity.compact),
          segments: const [ButtonSegment(value: false, label: Text('Visit result')), ButtonSegment(value: true, label: Text('Main group'))],
          selected: {_byGroup},
          onSelectionChanged: (s) => setState(() => _byGroup = s.first),
        ),
      ]),
      OutlinedButton.icon(
        onPressed: _groupColors.isEmpty ? null : _editGroupColors,
        icon: const Icon(Icons.palette_outlined, size: 16),
        label: const Text('Group colours'),
      ),
      OutlinedButton.icon(
        onPressed: _loading ? null : () => _load(),
        icon: const Icon(Icons.refresh, size: 16),
        label: const Text('Refresh'),
      ),
    ]);
  }

  // ── Summary tiles ─────────────────────────────────────────────────────

  Widget _tile(double w, String label, String value, String sub, {double? progress, VoidCallback? onTap, Color? color}) {
    return SizedBox(
      width: w,
      child: Material(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(label, style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
              const SizedBox(height: 4),
              Text(value, style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: color ?? AppTheme.textPrimary)),
              if (progress != null) ...[
                const SizedBox(height: 4),
                ClipRRect(borderRadius: BorderRadius.circular(3), child: LinearProgressIndicator(value: progress.clamp(0.0, 1.0), minHeight: 5, backgroundColor: const Color(0xFFE2E8F0), valueColor: const AlwaysStoppedAnimation(_cOrder))),
              ],
              const SizedBox(height: 4),
              Text(sub, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _tiles(double width, bool wide) {
    final n = wide ? 5 : 2;
    final w = (width - 10.0 * (n - 1)) / n;
    final out = _cards.where((c) => c.status == _St.onRoute).length;
    final cnt = (_Reason r) => _allFlags.where((f) => f.reason == r).length;
    return Wrap(spacing: 10, runSpacing: 10, children: [
      _tile(w, 'Salespeople out', '$out', 'of ${_cards.length} with a route or visits'),
      _tile(w, 'Routes started', '$_tTrips', '$_tClosed closed · ${_tTrips - _tClosed} still open'),
      _tile(w, 'Shops visited of planned', '$_tVisited of $_tPlanned', _tPlanned == 0 ? 'No planned shops' : '${(_tVisited * 100 / _tPlanned).round()}% done', progress: _tPlanned == 0 ? 0 : _tVisited / _tPlanned),
      _tile(w, 'Orders taken', '$_tOrders', '${_money(_tAmount)} booked'),
      _tile(w, 'Visits to check', '${_allFlags.length}', '${cnt(_Reason.outside)} outside · ${cnt(_Reason.notVerified)} not verified · ${cnt(_Reason.skipped)} skipped · ${cnt(_Reason.rapid)} too fast',
          color: _allFlags.isEmpty ? null : _cOutside, onTap: () => setState(() => _tab = 1)),
    ]);
  }

  // ── Side panel ────────────────────────────────────────────────────────

  Widget _panel() {
    final checks = _selUser == null ? _allFlags : _allFlags.where((f) => f.v.userId == _selUser).toList();
    Widget tab(String t, int i) => Expanded(
          child: InkWell(
            onTap: () => setState(() => _tab = i),
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: 11),
              decoration: BoxDecoration(border: Border(bottom: BorderSide(color: _tab == i ? AppTheme.primary : Colors.transparent, width: 2))),
              alignment: Alignment.center,
              child: Text(t, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: _tab == i ? AppTheme.primary : AppTheme.textSecondary)),
            ),
          ),
        );
    return Container(
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
      child: Column(children: [
        Row(children: [tab('Team · ${_cards.length}', 0), tab('To check · ${checks.length}', 1)]),
        const Divider(height: 1),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _error != null
                  ? Center(child: Padding(padding: const EdgeInsets.all(16), child: Text(_error!, style: const TextStyle(color: AppTheme.danger))))
                  : (_tab == 0 ? _teamTab() : _checkTab(checks)),
        ),
      ]),
    );
  }

  Widget _statusPill(_Card c) {
    String t;
    Color fg, bg;
    switch (c.status) {
      case _St.onRoute:
        t = 'On route'; fg = const Color(0xFF1D4ED8); bg = const Color(0xFFDBEAFE);
        break;
      case _St.notStarted:
        t = _isToday ? 'Not started' : 'Did not start'; fg = const Color(0xFF475569); bg = const Color(0xFFE2E8F0);
        break;
      case _St.closed:
        t = 'Route closed ${_t(c.endedAt)}'; fg = const Color(0xFF334155); bg = const Color(0xFFF1F5F9);
        break;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(10)),
      child: Text(t, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: fg)),
    );
  }

  Widget _badge(_Sp sp, {double size = 30}) => Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(color: sp.color, shape: BoxShape.circle),
        child: Text(sp.initials, style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: size * 0.38)),
      );

  Widget _teamTab() {
    final sel = _selCard;
    if (sel != null) return _detail(sel);
    if (_cards.isEmpty) return const Center(child: Padding(padding: EdgeInsets.all(20), child: Text('No salesperson has a route or visits for this day with these filters.', textAlign: TextAlign.center, style: TextStyle(color: AppTheme.textSecondary))));
    return ListView.separated(
      padding: const EdgeInsets.all(10),
      itemCount: _cards.length,
      separatorBuilder: (_, __) => const SizedBox(height: 8),
      itemBuilder: (_, i) {
        final c = _cards[i];
        final p = c.planned.length;
        return InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => _pickUser(c.sp.id),
          child: Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                _badge(c.sp),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(c.sp.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800)),
                    Text('${c.routeName.isEmpty ? 'No route' : c.routeName}${c.lastSeen == null ? '' : ' · last seen ${_t(c.lastSeen)}'}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
                  ]),
                ),
                _statusPill(c),
              ]),
              const SizedBox(height: 8),
              if (p > 0) ...[
                ClipRRect(borderRadius: BorderRadius.circular(3), child: LinearProgressIndicator(value: p == 0 ? 0 : c.plannedVisited / p, minHeight: 5, backgroundColor: const Color(0xFFE2E8F0), valueColor: AlwaysStoppedAnimation(c.sp.color))),
                const SizedBox(height: 4),
                Text('${c.plannedVisited} of $p shops', style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600)),
              ] else
                Text('${c.visited.length} shops visited', style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600)),
              const SizedBox(height: 2),
              Row(children: [
                Expanded(child: Text('${c.orders} orders · ${_money(c.amount)}', style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary))),
                if (c.flags.isNotEmpty) Text('${c.flags.length} to check', style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: _cOutside)),
              ]),
            ]),
          ),
        );
      },
    );
  }

  Widget _miniTile(String label, String value) => Container(
        width: 150,
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(color: const Color(0xFFF8FAFC), borderRadius: BorderRadius.circular(6), border: Border.all(color: AppTheme.border)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label, style: const TextStyle(fontSize: 10.5, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
          const SizedBox(height: 2),
          Text(value, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800)),
        ]),
      );

  Widget _detail(_Card c) {
    return ListView(padding: const EdgeInsets.all(12), children: [
      InkWell(onTap: () => _pickUser(null), child: const Padding(padding: EdgeInsets.only(bottom: 8), child: Text('‹ Whole team', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: AppTheme.primary)))),
      Row(children: [
        _badge(c.sp, size: 38),
        const SizedBox(width: 10),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(c.sp.name, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
          Text(c.routeName.isEmpty ? 'No route' : c.routeName, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
        ])),
        _statusPill(c),
      ]),
      const SizedBox(height: 10),
      Wrap(spacing: 8, runSpacing: 8, children: [
        _miniTile('Started', c.startedAt == null ? '-' : _t(c.startedAt)),
        _miniTile('Shops', c.planned.isEmpty ? '${c.visited.length} visited' : '${c.plannedVisited} of ${c.planned.length}'),
        _miniTile('Orders', '${c.orders} · ${_money(c.amount)}'),
        _miniTile('Distance', '${c.km.toStringAsFixed(1)} km'),
        _miniTile('Last seen', c.lastSeen == null ? '-' : _t(c.lastSeen)),
        _miniTile('To check', '${c.flags.length}'),
      ]),
      const SizedBox(height: 14),
      const Text('Stops today', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800)),
      const SizedBox(height: 6),
      if (c.stops.isEmpty) const Text('No stops yet.', style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
      for (final s in c.stops)
        InkWell(
          onTap: () {
            final shop = _shops[s.v.customerId];
            final at = shop?.p ?? s.v.p;
            _Flag? fl;
            for (final f in c.flags) { if (f.v.id == s.v.id) fl = f; }
            setState(() { _cardFlag = fl; _cardPin = fl == null && shop != null ? _pins.where((p) => p.shop.id == shop.id).firstOrNull : null; });
            if (at != null) _mapController.move(at, math.max(_zoom, 16));
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(width: 62, child: Text(_t(s.v.at), style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary))),
              Container(width: 8, height: 8, margin: const EdgeInsets.only(top: 4, right: 8), decoration: BoxDecoration(color: s.color, shape: BoxShape.circle)),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(s.shop, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700)),
                Text(s.result, style: TextStyle(fontSize: 11.5, color: s.color == _cNoOrder ? const Color(0xFF92400E) : s.color)),
                if (_stopExtra(s.v) != null) Text(_stopExtra(s.v)!, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
              ])),
            ]),
          ),
        ),
    ]);
  }

  // Distance from the shop when the visit was saved, and, if it reached the server late, when.
  String? _stopExtra(_Vis v) {
    final parts = <String>[];
    final d = v.dist;
    if (d != null && v.customerId.isNotEmpty) parts.add('${d >= 1000 ? '${(d / 1000).toStringAsFixed(1)} km' : '${d.round()} m'} from the shop');
    final sy = _synced[v.id];
    if (sy != null && v.at != null && sy.difference(v.at!).inMinutes >= 3) parts.add('reached the server ${_t(sy)}');
    return parts.isEmpty ? null : parts.join(' · ');
  }

  Widget _checkTab(List<_Flag> flags) {
    int n(_Reason r) => flags.where((f) => f.reason == r).length;
    final list = _chip == null ? flags : flags.where((f) => f.reason == _chip).toList();
    Widget chip(String t, _Reason? r, int count) => Padding(
          padding: const EdgeInsets.only(right: 6, bottom: 6),
          child: ChoiceChip(
            label: Text('$t $count', style: const TextStyle(fontSize: 11.5)),
            selected: _chip == r,
            visualDensity: VisualDensity.compact,
            onSelected: (_) => setState(() => _chip = r),
          ),
        );
    final byId = {for (final c in _cards) c.sp.id: c};
    return Column(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(10, 10, 10, 0),
        child: Wrap(children: [chip('All', null, flags.length), chip('Outside the shop', _Reason.outside, n(_Reason.outside)), chip('Not verified', _Reason.notVerified, n(_Reason.notVerified)), chip('Skipped', _Reason.skipped, n(_Reason.skipped)), chip('Too fast', _Reason.rapid, n(_Reason.rapid))]),
      ),
      Expanded(
        child: list.isEmpty
            ? const Center(child: Text('Nothing to check.', style: TextStyle(color: AppTheme.textSecondary)))
            : ListView.separated(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                itemCount: list.length,
                separatorBuilder: (_, __) => const SizedBox(height: 8),
                itemBuilder: (_, i) {
                  final f = list[i];
                  final cd = byId[f.v.userId];
                  final shop = _shops[f.v.customerId];
                  final col = _reasonColor(f.reason);
                  return Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(borderRadius: BorderRadius.circular(8), border: Border.all(color: _cardFlag == f ? col : AppTheme.border, width: _cardFlag == f ? 1.6 : 1)),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Row(children: [
                        Container(padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2), decoration: BoxDecoration(color: col.withOpacity(0.12), borderRadius: BorderRadius.circular(10)), child: Text(_reasonLabel(f.reason), style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: col))),
                        const Spacer(),
                        Text(_t(f.v.at), style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
                      ]),
                      const SizedBox(height: 6),
                      Text(shop?.name ?? 'Shop', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 2),
                      Text(f.detail, style: const TextStyle(fontSize: 12)),
                      const SizedBox(height: 4),
                      Text('${cd?.sp.name ?? 'Salesperson'}${(cd?.routeName ?? '').isEmpty ? '' : ' · ${cd!.routeName}'}', style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
                      Align(alignment: Alignment.centerLeft, child: TextButton.icon(style: TextButton.styleFrom(padding: EdgeInsets.zero, minimumSize: const Size(0, 28)), onPressed: () => _showFlag(f), icon: const Icon(Icons.my_location, size: 14), label: const Text('Show on map', style: TextStyle(fontSize: 12)))),
                    ]),
                  );
                },
              ),
      ),
    ]);
  }

  // ── Map ───────────────────────────────────────────────────────────────

  Color _groupCol(String g) => g.isEmpty ? _noGroupColor : (_groupColors[g] ?? _noGroupColor);

  Widget _pinWidget(_Pin p) {
    final dim = _selUser != null && !p.owners.contains(_selUser);
    Widget w;
    if (p.state == 3) {
      final c = _reasonColor(p.reason ?? _Reason.notVerified);
      w = Stack(alignment: Alignment.center, children: [
        Transform.rotate(angle: math.pi / 4, child: Container(width: 17, height: 17, decoration: BoxDecoration(color: c, border: Border.all(color: Colors.white, width: 2), boxShadow: const [BoxShadow(color: Colors.black38, blurRadius: 3)]))),
        const Text('!', style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w900)),
      ]);
    } else if (_byGroup) {
      final c = _groupCol(p.shop.group);
      final visited = p.state >= 1;
      w = Container(width: 16, height: 16, decoration: BoxDecoration(color: visited ? c : Colors.white, shape: BoxShape.circle, border: Border.all(color: visited ? Colors.white : c, width: visited ? 2 : 3), boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 2)]));
    } else {
      final fill = p.state == 2 ? _cOrder : (p.state == 1 ? _cNoOrder : Colors.white);
      final ring = p.state == 0 ? _cPlanned : Colors.white;
      w = Container(width: 16, height: 16, decoration: BoxDecoration(color: fill, shape: BoxShape.circle, border: Border.all(color: ring, width: p.state == 0 ? 2.5 : 2), boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 2)]));
    }
    return GestureDetector(
      onTap: () {
        _Flag? fl;
        for (final f in _allFlags) { if (f.v.customerId == p.shop.id && p.state == 3) fl = f; }
        setState(() { _cardFlag = fl; _cardPin = fl == null ? p : null; });
      },
      child: Opacity(opacity: dim ? 0.2 : 1, child: Center(child: w)),
    );
  }

  Widget _otherDot(_Shop s) => GestureDetector(
        onTap: () => setState(() { _cardFlag = null; _cardPin = _Pin(s, 0, null, {}); }),
        child: Center(child: Container(width: 11, height: 11, decoration: BoxDecoration(color: (_byGroup || _fGroup != null) ? _groupCol(s.group) : const Color(0xFF94A3B8), shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 1.5), boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 2)]))),
      );

  /// Shows every item when zoomed in; groups close ones into a numbered circle when zoomed out.
  List<Marker> _markers<T>(List<T> items, LatLng Function(T) at, Widget Function(T) one, {double size = 24, bool Function(T)? never}) {
    if (_zoom >= 13.5 || _exploded) {
      return [for (final i in items) Marker(point: at(i), width: size, height: size, child: one(i))];
    }
    final cell = 40 * 360 / (256 * math.pow(2, _zoom));
    final buckets = <String, List<T>>{};
    final out = <Marker>[];
    for (final i in items) {
      if (never != null && never(i)) {
        out.add(Marker(point: at(i), width: size, height: size, child: one(i)));
        continue;
      }
      final p = at(i);
      buckets.putIfAbsent('${(p.latitude / cell).floor()}_${(p.longitude / cell).floor()}', () => []).add(i);
    }
    for (final b in buckets.values) {
      if (b.length == 1) {
        out.add(Marker(point: at(b.first), width: size, height: size, child: one(b.first)));
        continue;
      }
      final lat = b.fold<double>(0, (s, e) => s + at(e).latitude) / b.length;
      final lng = b.fold<double>(0, (s, e) => s + at(e).longitude) / b.length;
      final c = LatLng(lat, lng);
      out.add(Marker(
        point: c,
        width: 34,
        height: 34,
        child: GestureDetector(
          onTap: () => _mapController.move(c, math.min(_zoom + 2, 17)),
          child: Container(
            alignment: Alignment.center,
            decoration: BoxDecoration(color: const Color(0xFF475569).withOpacity(0.85), shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 2)),
            child: Text('${b.length}', style: const TextStyle(color: Colors.white, fontSize: 11.5, fontWeight: FontWeight.w800)),
          ),
        ),
      ));
    }
    return out;
  }

  // While a day is replayed: the salesperson's initials above, and a dot on the exact position.
  Widget _replayMarker(_Card c) {
    return Stack(clipBehavior: Clip.none, children: [
      Positioned(
        top: 0, left: 11,
        child: Container(
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(color: Colors.white, shape: BoxShape.circle, border: Border.all(color: c.sp.color, width: 2), boxShadow: const [BoxShadow(color: Colors.black38, blurRadius: 4)]),
          child: _badge(c.sp, size: 24),
        ),
      ),
      Positioned(
        top: 24, left: 24,
        child: Container(width: 8, height: 8, decoration: BoxDecoration(color: c.sp.color, shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 1.5), boxShadow: const [BoxShadow(color: Colors.black38, blurRadius: 3)])),
      ),
    ]);
  }

  Widget _userMarker(_Card c) {
    final dim = _selUser != null && _selUser != c.sp.id;
    final note = c.status == _St.closed ? ' · closed' : '';
    if (_selUser != c.sp.id) {
      return GestureDetector(
        onTap: () => _pickUser(c.sp.id),
        child: Opacity(
          opacity: dim ? 0.25 : 1,
          child: Center(
            child: Container(
              padding: const EdgeInsets.all(2),
              decoration: BoxDecoration(color: Colors.white, shape: BoxShape.circle, border: Border.all(color: c.sp.color, width: 1.5), boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 4)]),
              child: _badge(c.sp, size: 22),
            ),
          ),
        ),
      );
    }
    return GestureDetector(
      onTap: () => _pickUser(c.sp.id),
      child: Opacity(
        opacity: dim ? 0.25 : 1,
        child: Container(
          padding: const EdgeInsets.fromLTRB(3, 3, 9, 3),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16), border: Border.all(color: c.sp.color, width: 1.5), boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 4)]),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            _badge(c.sp, size: 22),
            const SizedBox(width: 5),
            Flexible(child: Text('${c.sp.first}$note', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800))),
          ]),
        ),
      ),
    );
  }

  Widget _mapColumn() {
    return Column(children: [
      Expanded(child: ClipRRect(borderRadius: BorderRadius.circular(8), child: _mapStack())),
      const SizedBox(height: 8),
      _replayBar(),
    ]);
  }

  Widget _mapStack() {
    final sel = _selUser;
    final selCard = _selCard;
    final dimOthers = sel != null;
    final others = _showOther && !(_onlySel && _selUser != null)
        ? [for (final s in _shops.values) if (_groupOkShop(s) && !_pins.any((p) => p.shop.id == s.id)) s]
        : const <_Shop>[];
    final onlySel = _onlySel && _selUser != null;
    final shopPins = !_showRouteShops ? const <_Pin>[] : (onlySel ? _pins.where((p) => p.owners.contains(_selUser)).toList() : _pins);
    final replay = selCard == null || _playT <= 0 && !_playing ? null : _playAt(selCard.path, _playT);

    // The stop the replay has reached
    String? reachedId;
    if (replay != null && selCard != null) {
      for (final s in selCard.stops) { if (s.v.at != null && !s.v.at!.isAfter(replay.$2)) reachedId = s.v.id; }
    }
    final _Stop? reached = (reachedId != null && selCard != null) ? selCard.stops.firstWhere((s) => s.v.id == reachedId) : null;

    return Stack(children: [
      FlutterMap(
        mapController: _mapController,
        options: MapOptions(
          initialCenter: const LatLng(31.5204, 74.3587),
          initialZoom: 11,
          minZoom: 3,
          maxZoom: 18,
          onTap: (_, __) { if (_cardPin != null || _cardFlag != null) setState(() { _cardPin = null; _cardFlag = null; }); },
          onPositionChanged: (cam, _) {
            final z = cam.zoom;
            final changed = z.floor() != _zoom.floor() || (z >= 13.5) != (_zoom >= 13.5);
            _zoom = z;
            if (changed) {
              WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) setState(() {}); });
            }
          },
        ),
        children: [
          appTileLayer(),
          if (_showTracks)
            PolylineLayer(polylines: [
              for (final c in _cards)
                if (c.path.length >= 2)
                  Polyline(
                    points: [for (final p in c.path) p.$1],
                    strokeWidth: sel == c.sp.id ? 5 : 3,
                    color: c.sp.color.withOpacity(dimOthers && sel != c.sp.id ? 0.18 : 0.85),
                  ),
            ]),
          if (_cardFlag != null && _shops[_cardFlag!.v.customerId] != null && _cardFlag!.reason == _Reason.outside)
            CircleLayer(circles: [
              CircleMarker(point: _shops[_cardFlag!.v.customerId]!.p, radius: _radiusM, useRadiusInMeter: true, color: _cOutside.withOpacity(0.08), borderColor: _cOutside, borderStrokeWidth: 2),
            ]),
          if (others.isNotEmpty) MarkerLayer(markers: _markers<_Shop>(others, (s) => s.p, _otherDot, size: 16)),
          if (shopPins.isNotEmpty)
            MarkerLayer(markers: _markers<_Pin>(shopPins, (p) => p.shop.p, _pinWidget, size: 26, never: (p) => p.state == 3)),
          if (_cardFlag?.v.p != null && _cardFlag!.reason == _Reason.outside)
            MarkerLayer(markers: [
              Marker(point: _cardFlag!.v.p!, width: 30, height: 30, child: const Icon(Icons.place, color: _cOutside, size: 28)),
            ]),
          if (reached != null)
            MarkerLayer(markers: [
              Marker(point: _shops[reached.v.customerId]?.p ?? reached.v.p ?? replay!.$1, width: 34, height: 34, child: Container(decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: selCard!.sp.color, width: 3)))),
            ]),
          MarkerLayer(markers: [
            for (final c in _cards)
              if (c.lastPos != null && !(sel == c.sp.id && replay != null))
                Marker(point: c.lastPos!, width: sel == c.sp.id ? 150 : 30, height: sel == c.sp.id ? 32 : 30, alignment: sel == c.sp.id ? Alignment.topCenter : Alignment.center, child: _userMarker(c)),
            if (replay != null && selCard != null)
              Marker(point: replay.$1, width: 56, height: 56, child: _replayMarker(selCard)),
          ]),
          mapAttribution(),
        ],
      ),
      if (_loading) const Positioned(top: 0, left: 0, right: 0, child: LinearProgressIndicator(minHeight: 3)),
      Positioned(left: 12, top: 12, child: _mapCard()),
      Positioned(right: 12, top: 12, child: _showBox()),
      Positioned(right: 12, bottom: 30, child: _zoomControls()),
      Positioned(left: 12, bottom: 12, child: _legend()),
    ]);
  }

  bool _groupOkShop(_Shop s) => _fGroup == null || s.group == _fGroup;

  Widget _showBox() {
    final other = math.max(0, _shops.length - _pins.length);
    Widget row(String t, bool v, void Function(bool) f) => InkWell(
          onTap: () => setState(() => f(!v)),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              SizedBox(width: 22, height: 22, child: Checkbox(value: v, visualDensity: VisualDensity.compact, onChanged: (x) => setState(() => f(x ?? false)))),
              const SizedBox(width: 6),
              Text(t, style: const TextStyle(fontSize: 12)),
            ]),
          ),
        );
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(color: Colors.white.withOpacity(0.96), borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border), boxShadow: const [BoxShadow(color: Colors.black12, blurRadius: 6)]),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Show on map', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800)),
        const SizedBox(height: 4),
        row('Tracks', _showTracks, (v) => _showTracks = v),
        row('Shops on today\u2019s routes (${_pins.length})', _showRouteShops, (v) => _showRouteShops = v),
        row('Other shops ($other)', _showOther && !(_onlySel && _selUser != null), (v) => _showOther = v),
        const Divider(height: 10),
        row(_selUser == null ? 'Only the selected salesperson\u2019s shops (pick one)' : 'Only ${_selCard?.sp.first ?? 'the selected salesperson'}\u2019s shops', _onlySel, (v) => _onlySel = v),
      ]),
    );
  }

  void _toggleFull() {
    final next = !_full;
    setState(() => _full = next);
    try {
      if (next) {
        html.document.documentElement?.requestFullscreen();
      } else if (html.document.fullscreenElement != null) {
        html.document.exitFullscreen();
      }
    } catch (_) {}
  }

  // Pick a colour for each main group; saved for the whole organisation.
  Future<void> _editGroupColors() async {
    const choices = <Color>[
      Color(0xFF2F6FED), Color(0xFFEF4444), Color(0xFF16A34A), Color(0xFFF59E0B),
      Color(0xFF9333EA), Color(0xFF0891B2), Color(0xFFDB2777), Color(0xFF65A30D),
      Color(0xFFEA580C), Color(0xFF0D9488), Color(0xFF334155), Color(0xFF92400E),
      Color(0xFF1D4ED8), Color(0xFFBE123C), Color(0xFF4D7C0F), Color(0xFF7C3AED),
    ];
    final draft = Map<String, Color>.from(_groupColors);
    final groups = draft.keys.toList()..sort();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setD) => AlertDialog(
        title: const Text('Main group colours'),
        content: SizedBox(
          width: 460,
          height: 420,
          child: ListView(children: [
            for (final g in groups)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  SizedBox(width: 120, child: Text(g, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13))),
                  Expanded(
                    child: Wrap(spacing: 6, runSpacing: 6, children: [
                      for (final col in choices)
                        GestureDetector(
                          onTap: () => setD(() => draft[g] = col),
                          child: Container(
                            width: 24, height: 24,
                            decoration: BoxDecoration(
                              color: col, shape: BoxShape.circle,
                              border: Border.all(color: draft[g] == col ? Colors.black : Colors.white, width: draft[g] == col ? 2.5 : 1.5),
                              boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 2)],
                            ),
                          ),
                        ),
                    ]),
                  ),
                ]),
              ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
        ],
      )),
    );
    if (ok != true || !mounted) return;
    setState(() { _groupColors..clear()..addAll(draft); });
    try {
      final orgId = ref.read(currentUserProvider)?.orgId;
      if (orgId == null) return;
      await Supabase.instance.client.from('app_config').upsert({
        'org_id': orgId,
        'key': 'live_map.group_colors',
        'value': jsonEncode({for (final e in draft.entries) e.key: e.value.value}),
      }, onConflict: 'key,org_id,branch_id');
      final back = await Supabase.instance.client.from('app_config').select('value')
          .eq('org_id', orgId).eq('key', 'live_map.group_colors').limit(1);
      if ((back as List).isEmpty) throw StateError('not kept');
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Colours changed here but could not be saved for others ($e).')));
    }
  }

  Widget _zoomControls() {
    Widget b(IconData i, String tip, VoidCallback f) => Material(
          color: Colors.white,
          elevation: 2,
          borderRadius: BorderRadius.circular(6),
          child: InkWell(borderRadius: BorderRadius.circular(6), onTap: f, child: Tooltip(message: tip, child: SizedBox(width: 34, height: 34, child: Icon(i, size: 18)))),
        );
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: [
      Material(
        color: Colors.white,
        elevation: 2,
        borderRadius: BorderRadius.circular(6),
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: _fitTeam,
          child: const Padding(padding: EdgeInsets.symmetric(horizontal: 10, vertical: 8), child: Row(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.fit_screen, size: 16), SizedBox(width: 6), Text('Fit to team', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700))])),
        ),
      ),
      const SizedBox(height: 6),
      b(_full ? Icons.fullscreen_exit : Icons.fullscreen, _full ? 'Exit full screen' : 'Full screen', _toggleFull),
      const SizedBox(height: 4),
      Material(
        color: _exploded ? AppTheme.primary : Colors.white,
        elevation: 2,
        borderRadius: BorderRadius.circular(6),
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: () => setState(() => _exploded = !_exploded),
          child: Tooltip(
            message: _exploded ? 'Group nearby shops again' : 'Break the number circles: show every shop',
            child: SizedBox(width: 34, height: 34, child: Icon(Icons.blur_on, size: 18, color: _exploded ? Colors.white : null)),
          ),
        ),
      ),
      const SizedBox(height: 4),
      b(Icons.add, 'Zoom in', () => _mapController.move(_mapController.camera.center, math.min(_mapController.camera.zoom + 1, 18))),
      const SizedBox(height: 4),
      b(Icons.remove, 'Zoom out', () => _mapController.move(_mapController.camera.center, math.max(_mapController.camera.zoom - 1, 3))),
    ]);
  }

  Widget _legend() {
    Widget dot(Color fill, {Color? ring, String? t}) => Container(width: 12, height: 12, decoration: BoxDecoration(color: fill, shape: BoxShape.circle, border: ring == null ? null : Border.all(color: ring, width: 2)));
    Widget item(Widget w, String t) => Padding(padding: const EdgeInsets.only(right: 12), child: Row(mainAxisSize: MainAxisSize.min, children: [w, const SizedBox(width: 5), Text(t, style: const TextStyle(fontSize: 11))]));
    final items = <Widget>[
      if (!_byGroup) ...[
        item(dot(_cOrder), 'Visited, order taken'),
        item(dot(_cNoOrder), 'Visited, no order'),
        item(dot(Colors.white, ring: _cPlanned), 'Not visited yet'),
        item(Transform.rotate(angle: math.pi / 4, child: Container(width: 10, height: 10, color: _cOutside)), 'Visit to check'),
      ] else ...[
        for (final e in _groupColors.entries) item(dot(e.value), e.key),
        item(dot(Colors.white, ring: _cPlanned), 'Hollow = not visited yet'),
        item(Transform.rotate(angle: math.pi / 4, child: Container(width: 10, height: 10, color: _cOutside)), 'Visit to check'),
      ],
      const Text('Line and badge colour = salesperson', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700)),
    ];
    return Container(
      constraints: const BoxConstraints(maxWidth: 560),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(color: Colors.white.withOpacity(0.96), borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
      child: Wrap(runSpacing: 3, crossAxisAlignment: WrapCrossAlignment.center, children: items),
    );
  }

  /// The card next to a clicked shop or visit to check.
  Widget _mapCard() {
    final f = _cardFlag;
    final p = _cardPin;
    if (f == null && p == null) return const SizedBox.shrink();
    final byId = {for (final c in _cards) c.sp.id: c};
    final close = IconButton(visualDensity: VisualDensity.compact, icon: const Icon(Icons.close, size: 16), onPressed: () => setState(() { _cardFlag = null; _cardPin = null; }));
    Widget frame(List<Widget> kids) => Container(
          width: 290,
          padding: const EdgeInsets.fromLTRB(12, 8, 4, 12),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border), boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 10)]),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: kids),
        );
    if (f != null) {
      final cd = byId[f.v.userId];
      final shop = _shops[f.v.customerId];
      final col = _reasonColor(f.reason);
      return frame([
        Row(children: [
          Container(padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2), decoration: BoxDecoration(color: col.withOpacity(0.12), borderRadius: BorderRadius.circular(10)), child: Text(_reasonLabel(f.reason), style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: col))),
          const Spacer(),
          close,
        ]),
        Padding(
          padding: const EdgeInsets.only(right: 8),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(shop?.name ?? 'Shop', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800)),
            const SizedBox(height: 3),
            Text(f.detail, style: const TextStyle(fontSize: 12.5)),
            const SizedBox(height: 6),
            Text('${cd?.sp.name ?? 'Salesperson'} · ${_t(f.v.at)}${(cd?.routeName ?? '').isEmpty ? '' : ' · ${cd!.routeName}'}', style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
            if ((shop?.group ?? '').isNotEmpty) Text('Main group: ${shop!.group}', style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
            if (f.reason == _Reason.outside) const Padding(padding: EdgeInsets.only(top: 4), child: Text('Circle = the shop\u2019s allowed area. Pin = where the visit was saved.', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary))),
          ]),
        ),
      ]);
    }
    final shop = p!.shop;
    final visitors = [for (final id in p.owners) if (byId[id] != null) byId[id]!];
    final lines = <String>[];
    for (final c in visitors) {
      for (final s in c.stops) {
        if (s.v.customerId == shop.id) lines.add('${c.sp.name}, ${_t(s.v.at)}: ${s.result}');
      }
    }
    return frame([
      Row(children: [
        Expanded(child: Padding(padding: const EdgeInsets.only(top: 6), child: Text(shop.name, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800)))),
        close,
      ]),
      Padding(
        padding: const EdgeInsets.only(right: 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('${shop.code.isEmpty ? '' : '${shop.code} · '}${shop.group.isEmpty ? 'No main group' : shop.group}', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
          if (visitors.isNotEmpty) Text('Route: ${visitors.map((c) => c.routeName).where((e) => e.isNotEmpty).toSet().join(', ')}', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
          const SizedBox(height: 6),
          if (lines.isEmpty) const Text('Not visited yet today.', style: TextStyle(fontSize: 12.5)) else for (final l in lines) Text(l, style: const TextStyle(fontSize: 12.5)),
        ]),
      ),
    ]);
  }

  // ── Replay bar ────────────────────────────────────────────────────────

  Widget _replayBar() {
    final c = _selCard;
    final box = BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border));
    if (c == null || c.path.length < 2) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: box,
        child: Text(c == null ? 'Pick a salesperson on the map or in the Team list to replay their day stop by stop.' : 'Not enough points to replay ${c.sp.first}\u2019s day yet.', style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
      );
    }
    final t0 = c.path.first.$2, t1 = c.path.last.$2;
    final total = math.max(1, t1.difference(t0).inMilliseconds);
    final now = t0.add(Duration(milliseconds: (total * _playT).round()));
    Widget speed(double s) => Padding(
          padding: const EdgeInsets.only(left: 4),
          child: ChoiceChip(label: Text(s < 1 ? '${s}×' : '${s.round()}×', style: const TextStyle(fontSize: 11.5)), selected: _speed == s, visualDensity: VisualDensity.compact, onSelected: (_) => setState(() => _speed = s)),
        );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: box,
      child: Row(children: [
        IconButton(icon: Icon(_playing ? Icons.pause_circle_filled : Icons.play_circle_fill, size: 30, color: c.sp.color), tooltip: _playing ? 'Pause' : 'Play', onPressed: _togglePlay),
        Text(_t(t0), style: const TextStyle(fontSize: 11.5)),
        const SizedBox(width: 6),
        Expanded(
          child: LayoutBuilder(builder: (ctx, bc) {
            return SizedBox(
              height: 34,
              child: Stack(alignment: Alignment.center, children: [
                for (final s in c.stops)
                  if (s.v.at != null)
                    Positioned(
                      left: 12 + (bc.maxWidth - 24) * (s.v.at!.difference(t0).inMilliseconds / total).clamp(0.0, 1.0) - 2.5,
                      top: 3,
                      child: Container(width: 5, height: 8, color: s.color),
                    ),
                SliderTheme(
                  data: SliderTheme.of(ctx).copyWith(trackHeight: 3, thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7), activeTrackColor: c.sp.color, thumbColor: c.sp.color),
                  child: Slider(
                    value: _playT.clamp(0.0, 1.0),
                    onChanged: (v) => setState(() => _playT = v),
                  ),
                ),
              ]),
            );
          }),
        ),
        const SizedBox(width: 6),
        Text(_t(t1), style: const TextStyle(fontSize: 11.5)),
        const SizedBox(width: 10),
        SizedBox(width: 62, child: Text(_t(now), style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800))),
        speed(0.25), speed(0.5), speed(1), speed(4), speed(16),
      ]),
    );
  }
}

/// "Live · updated 30 s ago" (today) or "Past day". Ticks on its own, so the map is not rebuilt for it.
class _AgoBadge extends StatefulWidget {
  final bool live;
  final DateTime? updated;
  const _AgoBadge({required this.live, required this.updated});
  @override
  State<_AgoBadge> createState() => _AgoBadgeState();
}

class _AgoBadgeState extends State<_AgoBadge> {
  Timer? _t;
  @override
  void initState() {
    super.initState();
    _t = Timer.periodic(const Duration(seconds: 10), (_) { if (mounted) setState(() {}); });
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    String text;
    Color fg, bg;
    if (widget.live) {
      final s = widget.updated == null ? 0 : DateTime.now().difference(widget.updated!).inSeconds;
      final ago = s < 60 ? '${math.max(s, 0)} s ago' : '${s ~/ 60} min ago';
      text = 'Live · updated $ago';
      fg = const Color(0xFF166534);
      bg = const Color(0xFFDCFCE7);
    } else {
      text = 'Past day';
      fg = const Color(0xFF475569);
      bg = const Color(0xFFE2E8F0);
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(14)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (widget.live) Container(width: 7, height: 7, margin: const EdgeInsets.only(right: 6), decoration: BoxDecoration(color: fg, shape: BoxShape.circle)),
        Text(text, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: fg)),
      ]),
    );
  }
}
