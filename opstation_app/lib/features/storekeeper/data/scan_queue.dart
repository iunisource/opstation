import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/sync/connectivity_service.dart';
import 'count_api.dart';

final _rnd = Random.secure();
String newScanId() {
  String h(int n) => List.generate(n, (_) => _rnd.nextInt(16).toRadixString(16)).join();
  return '${h(8)}-${h(4)}-4${h(3)}-${(8 + _rnd.nextInt(4)).toRadixString(16)}${h(3)}-${h(12)}';
}

/// One counted entry waiting to go to the server.
class QueuedScan {
  final String uuid, countId, countNo, kind; // kind: barcode | carton | product
  final int round;
  final String value; // the barcode, the carton label, or the product id
  final num qty;
  final DateTime at;
  final String label; // what to show the person
  final String? productId; // known product (for the on-screen tally), if any
  QueuedScan({
    required this.uuid, required this.countId, required this.countNo, required this.round, required this.kind,
    required this.value, required this.qty, required this.at, required this.label, this.productId,
  });

  Map<String, dynamic> toRpc() => {
        'client_uuid': uuid,
        'scanned_at': at.toUtc().toIso8601String(),
        'device': 'android-app',
        if (kind == 'carton') 'carton_serial': value,
        if (kind == 'barcode') ...{'barcode': value, 'qty': qty},
        if (kind == 'product') ...{'product_id': value, 'qty': qty},
      };

  Map<String, dynamic> toJson() => {
        'uuid': uuid, 'countId': countId, 'countNo': countNo, 'round': round, 'kind': kind, 'value': value,
        'qty': qty, 'at': at.toIso8601String(), 'label': label, 'productId': productId,
      };

  factory QueuedScan.fromJson(Map<String, dynamic> j) => QueuedScan(
        uuid: j['uuid'] as String, countId: j['countId'] as String, countNo: '${j['countNo'] ?? ''}',
        round: (j['round'] as num).toInt(), kind: j['kind'] as String, value: j['value'] as String,
        qty: j['qty'] as num, at: DateTime.parse(j['at'] as String), label: '${j['label'] ?? ''}',
        productId: j['productId'] as String?,
      );
}

/// An entry the server turned down (or that could not be sent).
class ScanProblem {
  final String countNo, label, message;
  final DateTime when;
  ScanProblem(this.countNo, this.label, this.message, this.when);
  Map<String, dynamic> toJson() => {'c': countNo, 'l': label, 'm': message, 'w': when.toIso8601String()};
  factory ScanProblem.fromJson(Map<String, dynamic> j) =>
      ScanProblem('${j['c']}', '${j['l']}', '${j['m']}', DateTime.tryParse('${j['w']}') ?? DateTime.now());
}

/// Offline-first store for counting.
///
/// A scan is written to the phone first and sent when there is a connection: right away when online, again
/// when the connection returns, every 20 seconds, and when the app comes back to the screen. Each scan has its
/// own id, so sending it twice never counts it twice. The task list is kept on the phone too, so the list of
/// items is there with no signal.
class ScanQueue extends ChangeNotifier {
  static const _kQueue = 'sk_scan_queue_v1', _kProblems = 'sk_scan_problems_v1', _kTasks = 'sk_tasks_v1', _kCartons = 'sk_cartons_done_v1';
  final Set<String> _cartonsDone = {}; // 'countId|round|C-2612-001' for labels that already went up

  final List<QueuedScan> _items = [];
  final List<ScanProblem> _problems = [];
  List<Map<String, dynamic>> tasks = [];
  DateTime? tasksAt;
  bool tasksFromCache = false;
  bool flushing = false;
  bool online = true;
  String? lastError;
  String? _org;
  bool _loaded = false;
  Timer? _timer;
  StreamSubscription<bool>? _sub;

  List<QueuedScan> get items => List.unmodifiable(_items);
  List<ScanProblem> get problems => List.unmodifiable(_problems);
  int get pending => _items.length;

  Future<void> start() async {
    await _load();
    _sub = ConnectivityService().watchOnline().listen((on) {
      online = on;
      notifyListeners();
      if (on) flush();
    });
    _timer = Timer.periodic(const Duration(seconds: 20), (_) => flush());
    flush();
  }

  void stop() {
    _timer?.cancel();
    _sub?.cancel();
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }

  Future<void> _load() async {
    if (_loaded) return;
    _loaded = true;
    final p = await SharedPreferences.getInstance();
    try {
      for (final e in (jsonDecode(p.getString(_kQueue) ?? '[]') as List)) {
        _items.add(QueuedScan.fromJson(Map<String, dynamic>.from(e as Map)));
      }
      for (final e in (jsonDecode(p.getString(_kProblems) ?? '[]') as List)) {
        _problems.add(ScanProblem.fromJson(Map<String, dynamic>.from(e as Map)));
      }
      for (final e in (jsonDecode(p.getString(_kCartons) ?? '[]') as List)) {
        _cartonsDone.add('$e');
      }
      final t = p.getString(_kTasks);
      if (t != null) {
        final m = jsonDecode(t) as Map<String, dynamic>;
        tasks = (m['tasks'] as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
        tasksAt = DateTime.tryParse('${m['at']}');
        tasksFromCache = true;
      }
    } catch (_) {}
    notifyListeners();
  }

  Future<void> _save() async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_kQueue, jsonEncode(_items.map((e) => e.toJson()).toList()));
    await p.setString(_kProblems, jsonEncode(_problems.map((e) => e.toJson()).toList()));
  }

  Future<void> add(QueuedScan s) async {
    _items.add(s);
    notifyListeners();
    await _save();
    flush();
  }

  /// Take back an entry that has not gone up yet.
  Future<bool> undo(String uuid) async {
    final n = _items.length;
    _items.removeWhere((e) => e.uuid == uuid);
    final removed = _items.length != n;
    if (removed) {
      notifyListeners();
      await _save();
    }
    return removed;
  }

  Future<void> dismissProblems() async {
    _problems.clear();
    notifyListeners();
    await _save();
  }

  /// What the server already holds for this item in this round (kept up to date on the phone as scans go up).
  num serverQty(String countId, int round, String productId) {
    for (final t in tasks) {
      if ('${t['count_id']}' == countId && (t['round'] as num).toInt() == round && '${t['product_id']}' == productId) {
        return (t['counted_qty'] as num?) ?? 0;
      }
    }
    return 0;
  }

  /// The item's total as the person sees it: uploaded plus still waiting on the phone.
  num totalQty(String countId, int round, String productId) => serverQty(countId, round, productId) + pendingQty(countId, round, productId);

  bool cartonCounted(String countId, int round, String no) => _cartonsDone.contains('$countId|$round|${no.toUpperCase()}');

  num pendingQty(String countId, int round, String productId) => _items
      .where((e) => e.countId == countId && e.round == round && e.productId == productId)
      .fold<num>(0, (a, e) => a + e.qty);

  List<QueuedScan> pendingFor(String countId, int round) =>
      _items.where((e) => e.countId == countId && e.round == round).toList();

  /// The tasks from the server, or the ones kept on the phone when there is no connection.
  Future<void> refreshTasks(String org) async {
    _org = org;
    try {
      final t = await CountApi.myTasks(org).timeout(const Duration(seconds: 20));
      tasks = t;
      tasksAt = DateTime.now();
      tasksFromCache = false;
      final p = await SharedPreferences.getInstance();
      await p.setString(_kTasks, jsonEncode({'at': tasksAt!.toIso8601String(), 'tasks': t}));
    } catch (_) {
      tasksFromCache = true;
    }
    notifyListeners();
  }

  Future<void> _saveTasks() async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_kTasks, jsonEncode({'at': (tasksAt ?? DateTime.now()).toIso8601String(), 'tasks': tasks}));
  }

  /// What went up is now counted on the server: show it that way straight away, not only after the list is reloaded.
  Future<void> _markCounted(List<QueuedScan> sent) async {
    var unknown = false;
    for (final s in sent) {
      if (s.kind == 'carton') _cartonsDone.add('${s.countId}|${s.round}|${s.value.toUpperCase()}');
      if (s.productId == null) {
        unknown = true;
        continue;
      }
      for (final t in tasks) {
        if ('${t['count_id']}' == s.countId && (t['round'] as num).toInt() == s.round && '${t['product_id']}' == s.productId) {
          t['counted'] = true;
          t['counted_qty'] = ((t['counted_qty'] as num?) ?? 0) + s.qty;
        }
      }
    }
    notifyListeners();
    await _saveTasks();
    final pr = await SharedPreferences.getInstance();
    await pr.setStringList(_kCartons, _cartonsDone.toList());
    if (unknown && _org != null) await refreshTasks(_org!);
  }

  /// This person submitted the round: nothing in it can be changed any more.
  Future<void> markSubmitted(String countId, int round) async {
    for (final t in tasks) {
      if ('${t['count_id']}' == countId && (t['round'] as num).toInt() == round) t['submitted'] = true;
    }
    notifyListeners();
    await _saveTasks();
  }

  /// Send what is waiting. Returns how many went through.
  Future<int> flush() async {
    if (flushing || _items.isEmpty) return 0;
    flushing = true;
    lastError = null;
    notifyListeners();
    var sent = 0;
    final done = <QueuedScan>[];
    try {
      final groups = <String, List<QueuedScan>>{};
      for (final s in List.of(_items)) {
        groups.putIfAbsent('${s.countId}|${s.round}', () => []).add(s);
      }
      for (final g in groups.values) {
        for (var i = 0; i < g.length; i += 40) {
          final chunk = g.sublist(i, min(i + 40, g.length));
          try {
            final r = await CountApi.submitScans(chunk.first.countId, chunk.first.round, chunk.map((e) => e.toRpc()).toList())
                .timeout(const Duration(seconds: 30));
            final refused = <String, String>{
              for (final x in ((r['refused'] as List?) ?? const []))
                '${(x as Map)['client_uuid']}': '${x['message']}',
            };
            for (final s in chunk) {
              _items.removeWhere((e) => e.uuid == s.uuid);
              final m = refused[s.uuid];
              if (m != null) {
                _problems.add(ScanProblem(s.countNo, s.label, m, DateTime.now()));
              } else {
                sent++;
                done.add(s);
              }
            }
          } on PostgrestException catch (e) {
            if (e.code == 'P0001') {
              // The server said no to the whole batch (count closed, wrong round...). Retrying will not help.
              for (final s in chunk) {
                _items.removeWhere((x) => x.uuid == s.uuid);
                _problems.add(ScanProblem(s.countNo, s.label, e.message, DateTime.now()));
              }
            } else {
              lastError = e.message;
              return sent;
            }
          } catch (_) {
            lastError = 'No connection. Your counts are kept on this phone and will go up on their own.';
            return sent;
          }
          await _save();
        }
      }
    } finally {
      flushing = false;
      notifyListeners();
      if (done.isNotEmpty) await _markCounted(done);
    }
    return sent;
  }
}

final scanQueueProvider = ChangeNotifierProvider<ScanQueue>((ref) {
  final q = ScanQueue();
  q.start();
  ref.onDispose(q.stop);
  return q;
});
