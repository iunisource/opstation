import '../../../core/printing/label_printer.dart';
import 'package:opstation_web/core/utils/friendly_error.dart';
import 'package:flutter/material.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
// ignore: avoid_web_libraries_in_flutter
import 'dart:html' as html;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:intl/intl.dart';
import 'package:barcode/barcode.dart' as bc;
import '../../../core/format/money.dart';
import '../../../core/search/text_search.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/adaptive_master_detail.dart';
import '../../auth/auth_controller.dart';
import '../../../core/layout/main_layout.dart';
import '../../../core/notifications/global_job_alert.dart';
import '../../../core/permissions/access_control.dart';
import 'package:go_router/go_router.dart';
import 'running_dot.dart';
import '../widgets/bom_specs_box.dart';
import '../services/production_labels.dart';
import '../services/batch_tracking.dart';
import 'package:opstation_web/core/widgets/branch_empty_hint.dart';
import '../../../core/format/time_format.dart';
import '../services/voucher_prefix.dart';

class _JobMat {
  static int _seq = 0;
  final String id = 'jm_${DateTime.now().microsecondsSinceEpoch}_${_seq++}';
  String? productId; String productLabel = '';
  final TextEditingController qtyCtrl = TextEditingController();
  double get qty => double.tryParse(qtyCtrl.text) ?? 0;
  void dispose() { qtyCtrl.dispose(); }
}

class _JobOh {
  static int _seq = 0;
  final String id = 'jo_${DateTime.now().microsecondsSinceEpoch}_${_seq++}';
  String costType;
  final TextEditingController descCtrl = TextEditingController();
  final TextEditingController amountCtrl = TextEditingController();
  _JobOh({this.costType = 'overhead'});
  double get amount => double.tryParse(amountCtrl.text) ?? 0;
  void dispose() { descCtrl.dispose(); amountCtrl.dispose(); }
}

class ErpJobCardScreen extends ConsumerStatefulWidget {
  const ErpJobCardScreen({super.key});
  @override
  ConsumerState<ErpJobCardScreen> createState() => _State();
}

class _State extends ConsumerState<ErpJobCardScreen> {
  List<Map<String, dynamic>> _products = [];
  Map<String, String> _prodLabel = {};
  Map<String, double> _prodCost = {};
  Map<String, String> _prodUom = {};  // product_id -> base UOM abbreviation/name
  Map<String, double> _prodStock = {}; // product_id -> qty in hand at branch
  bool _loadingProducts = true;

  List<Map<String, dynamic>> _customers = [];
  Map<String, String> _custLabel = {};

  List<Map<String, dynamic>> _boms = [];
  List<Map<String, dynamic>> _users = [];
  List<Map<String, dynamic>> _checkpoints = [];

  List<Map<String, dynamic>> _jobs = [];
  bool _loadingList = true;
  String _listSearch = '';
  String _statusFilter = 'all'; // all | queued | in_progress | completed | cancelled
  bool _groupByCustomer = false; // group the active list by customer
  String? _custFilter; // list filter: show only this customer's jobs (null = all)
  List<MapEntry<String, String>> _jobCustOptions = const []; // customers-with-jobs (id->label) for the searchable filter
  bool _completedExpanded = false; // the collapsible "Completed" drawer section
  bool _drawerOpen = true;

  Map<String, dynamic>? _current;
  List<Map<String, dynamic>> _runs = [];
  List<Map<String, dynamic>> _auditTrail = [];
  int _auditSeq = 0;
  String _origMatSig = '';
  String _origOhSig = '';
  DateTime _date = DateTime.now();
  String? _bomId; String _bomLabel = '';
  // Production specs of the picked BOM (fresh row + attached files).
  Map<String, dynamic>? _specBom;
  List<Map<String, dynamic>> _specDocs = const [];
  String? _fgId; String _fgLabel = '';
  Map<String, String> _prodName = {}; // product id -> plain name (labels)
  Map<String, String> _prodCode = {}; // product id -> barcode, else SKU (labels)
  double _bomBaseQty = 1;
  bool _openEnded = false; // open-ended production: no fixed planned target
  final _plannedQtyCtrl = TextEditingController(text: '1');
  final _priorityCtrl = TextEditingController(text: '0');
  final _wcCtrl = TextEditingController();
  String? _assignedTo;
  List<Map<String, dynamic>> _workCenters = [];
  List<Map<String, dynamic>> _workers = [];
  String? _assignedWorkerId;
  String? _customerId; String _customerLabel = '';
  final _notesCtrl = TextEditingController();
  String _status = 'queued';
  List<_JobMat> _materials = [];
  List<_JobOh> _overheads = [];
  List<Map<String, dynamic>> _baseComps = [];
  List<Map<String, dynamic>> _baseOh = [];
  bool _saving = false;
  bool _busy = false;
  RealtimeChannel? _channel;
  Timer? _rtDebounce;
  StreamSubscription<html.Event>? _visSub; // catch up on tab re-focus
  bool _resubscribing = false;

  // ── Job-card price visibility ────────────────────────────────────────────
  // When org.job_card_price_restrict is ON, prices (screen + priced print) are
  // limited to admins and the explicitly-selected users; everyone else still
  // gets the internal, no-price copy. When OFF, the old production_cost report
  // grant governs visibility.
  bool _priceRestrict = false;       // org.job_card_price_restrict toggle
  Set<String> _priceUserIds = {};    // org.job_card_price_users (allowed viewers)

  // ── New-job alert / acknowledgement flow ─────────────────────────────────
  bool _ackFlowEnabled = false;      // org.job_ack_flow toggle
  Timer? _buzzTimer;                 // fires every 5 min while unacked jobs exist
  Timer? _buzzStopTimer;             // pauses the current buzz after ~22s
  html.AudioElement? _buzzEl;        // looped buzzer clip
  String _buzzUri = '';             // lazily-built WAV data URI
  bool _ackDialogOpen = false;       // guard against stacked pop-ups
  Set<String> _prevUnackedIds = {};  // to detect a freshly-arrived new job

  String? get _uid => ref.read(currentUserProvider)?.id;

  // A job needs acknowledgement if the feature is on, it is still queued, and
  // nobody has noted it yet. The buzzer/pop-up ignore jobs THIS user created
  // (they already know) but the manual "Note & Print" button still shows.
  bool _jobUnacked(Map<String, dynamic> j) =>
      _ackFlowEnabled &&
      j['acknowledged_at'] == null &&
      ((j['status'] as String?) ?? 'queued') == 'queued';

  bool _jobNeedsMyAck(Map<String, dynamic> j) =>
      _jobUnacked(j) && (j['created_by'] as String?) != _uid;

  List<Map<String, dynamic>> get _buzzableJobs =>
      _jobs.where(_jobNeedsMyAck).toList();

  String? get _orgId => ref.read(currentUserProvider)?.orgId;
  String? get _branchId => ref.read(selectedBranchProvider)?['id'] as String?;
  bool get _editable => _status == 'draft' || _status == 'queued' || _status == 'in_progress';
  double get _plannedQty => double.tryParse(_plannedQtyCtrl.text) ?? 0;
  double get _producedQty => (_current?['produced_qty'] as num? ?? 0).toDouble();
  double get _remainingQty => (_plannedQty - _producedQty);
  // Display helpers: never show negative "left"; overproduction shows as "over".
  double get _leftQty => _remainingQty > 0 ? _remainingQty : 0;
  // Batches can be posted while the job is live and either has qty left OR is
  // open-ended (no target — planned is 0, so "remaining" is never > 0).
  bool get _canProduce => _current != null && _status != 'cancelled' && _status != 'completed' &&
      (_openEnded || _remainingQty > 0);
  String _leftLabel(double planned, double produced) {
    final rem = planned - produced;
    if (rem >= 0) return '${_trim(rem)} left';
    return '+${_trim(-rem)} over';
  }
  double get _componentsCost => _materials.fold(0.0, (s, l) => s + l.qty * (_prodCost[l.productId] ?? 0));
  double get _laborOhCost => _overheads.fold(0.0, (s, l) => s + l.amount);
  double get _totalCost => _componentsCost + _laborOhCost;
  // For open-ended jobs the recipe is stored per unit, so components cost IS
  // the per-unit material cost (labor/overhead is entered per run at run time).
  double get _unitCost => _openEnded ? _componentsCost : (_plannedQty > 0 ? _totalCost / _plannedQty : 0);

  @override
  void initState() {
    super.initState();
    // When the tab is un-minimised / refocused, resync the drawer immediately
    // instead of waiting for the next realtime event.
    _visSub = html.document.onVisibilityChange.listen((_) {
      if (html.document.visibilityState == 'visible') {
        final o = _orgId;
        if (o != null) _subscribe(o);
        _refreshList();
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      _pendingJobId = _jobIdFromUrl();
      _loadUsers(); _loadWorkCenters(); _loadWorkers(); _loadCustomers(); _loadCheckpoints();
      await _loadAckSetting();
      _loadPriceSetting();
      await Future.wait([_loadProducts(), _loadBoms()]);
      await _loadJobs();
      if (_pendingJobId != null && mounted) {
        final m = _jobs.where((j) => j['id'] == _pendingJobId).toList();
        if (m.isNotEmpty) {
          _loadJob(m.first, promptAck: true);
        } else {
          try {
            final row = await Supabase.instance.client.from('job_cards').select().eq('id', _pendingJobId!).maybeSingle();
            if (row != null && mounted) _loadJob(Map<String, dynamic>.from(row as Map), promptAck: true);
          } catch (_) {}
        }
        _pendingJobId = null;
      }
      // Fresh-mount case for the global "Open & note" alert: if a job was
      // requested before this screen existed, open it now.
      final requested = ref.read(jobCardOpenRequestProvider);
      if (requested != null && mounted) _openRequestedJob(requested);
    });
  }

  String? _pendingJobId;
  String? _jobIdFromUrl() {
    try {
      final id = GoRouterState.of(context).uri.queryParameters['id'];
      if (id != null && id.isNotEmpty) return id;
    } catch (_) {}
    final href = html.window.location.href;
    final qIdx = href.lastIndexOf('?');
    if (qIdx == -1) return null;
    return Uri.splitQueryString(href.substring(qIdx + 1))['id'];
  }

  @override
  void dispose() {
    _rtDebounce?.cancel();
    _visSub?.cancel();
    _disarmBuzzer();
    try { _buzzEl?.pause(); } catch (_) {}
    final ch = _channel;
    if (ch != null) Supabase.instance.client.removeChannel(ch);
    _plannedQtyCtrl.dispose(); _priorityCtrl.dispose(); _wcCtrl.dispose(); _notesCtrl.dispose();
    for (final l in _materials) {
      l.dispose();
    }
    for (final l in _overheads) {
      l.dispose();
    }
    super.dispose();
  }

  void _snack(String m) { if (!mounted) return; ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating)); }
  static String _trim(double v) { if (v == v.roundToDouble()) return v.toStringAsFixed(0); return v.toString(); }
  static String _money(num v) => money(v);

  // ---------- loaders ----------
  Future<void> _loadProducts() async {
    final orgId = _orgId;
    if (orgId == null) { await Future.delayed(const Duration(milliseconds: 500)); if (mounted) _loadProducts(); return; }
    try {
      final List<Map<String, dynamic>> all = [];
      int from = 0; const page = 1000;
      while (true) {
        final rows = await Supabase.instance.client.from('products')
            .select('id, name, sku, barcode, cost_price, uoms(abbreviation, name)').eq('org_id', orgId).eq('is_active', true)
            .order('name').range(from, from + page - 1);
        final list = List<Map<String, dynamic>>.from(rows);
        all.addAll(list);
        if (list.length < page) break;
        from += page; if (from > 100000) break;
      }
      final items = all.map((p) => {'id': p['id'], 'label': "${p['sku'] != null && (p['sku'] as String).isNotEmpty ? '${p['sku']} — ' : ''}${p['name'] ?? ''}"}).toList();
      if (mounted) {
        setState(() {
        _products = items;
        _prodLabel = {for (final p in items) p['id'] as String: p['label'] as String};
        _prodCost = {for (final p in all) p['id'] as String: (p['cost_price'] as num? ?? 0).toDouble()};
        _prodName = {for (final p in all) p['id'] as String: '${p['name'] ?? ''}'};
        _prodCode = {for (final p in all) p['id'] as String:
            ('${p['barcode'] ?? ''}'.trim().isNotEmpty ? '${p['barcode']}' : '${p['sku'] ?? ''}').trim()};
        _prodUom = {for (final p in all) p['id'] as String: ((p['uoms']?['abbreviation'] as String?)?.trim().isNotEmpty == true ? p['uoms']['abbreviation'] as String : (p['uoms']?['name'] as String? ?? ''))};
        _loadingProducts = false;
      });
      }
      _loadStock();
    } catch (e) { if (mounted) { _snack(friendlyError('Products load error', e)); setState(() => _loadingProducts = false); } }
  }

  /// Stock in hand per product at the selected branch — used to show
  /// component availability against required qty in the recipe.
  Future<void> _loadStock() async {
    final orgId = _orgId; final branch = _branchId;
    if (orgId == null || branch == null) return;
    try {
      final rows = await Supabase.instance.client.from('inventory_stock')
          .select('product_id, quantity').eq('org_id', orgId).eq('branch_id', branch);
      final m = <String, double>{};
      for (final s in rows as List) {
        final pid = s['product_id'] as String;
        m[pid] = (m[pid] ?? 0) + ((s['quantity'] as num?)?.toDouble() ?? 0);
      }
      if (mounted) setState(() => _prodStock = m);
    } catch (_) {/* stock is advisory; ignore load errors */}
  }

  Future<void> _loadBoms() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final rows = await Supabase.instance.client.from('bom_headers').select().eq('org_id', orgId).eq('status', 'active').order('code').limit(500);
      if (mounted) setState(() => _boms = List<Map<String, dynamic>>.from(rows));
    } catch (_) {}
  }

  Future<void> _loadUsers() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final rows = await Supabase.instance.client.from('users').select('id, name').eq('org_id', orgId).or('role.is.null,role.neq.retailer').order('name').limit(500);
      if (mounted) setState(() => _users = List<Map<String, dynamic>>.from(rows));
    } catch (_) {}
  }

  Future<void> _loadWorkCenters() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final rows = await Supabase.instance.client.from('work_centers').select().eq('org_id', orgId).order('name').limit(500);
      if (mounted) setState(() => _workCenters = List<Map<String, dynamic>>.from(rows));
    } catch (_) {}
  }

  Future<void> _loadWorkers() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final rows = await Supabase.instance.client.from('workers').select().eq('org_id', orgId).order('name').limit(500);
      if (mounted) setState(() => _workers = List<Map<String, dynamic>>.from(rows));
    } catch (_) {}
  }

  Future<void> _loadCustomers() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final rows = await Supabase.instance.client.from('customers').select('id, shop_name, code').eq('org_id', orgId).order('shop_name').limit(5000);
      final list = List<Map<String, dynamic>>.from(rows);
      if (mounted) {
        setState(() {
        _customers = list;
        _custLabel = {for (final c in list) c['id'] as String:
          "${(c['code'] != null && (c['code'] as String).isNotEmpty) ? '${c['code']} — ' : ''}${c['shop_name'] ?? ''}"};
        // keep an open job's loaded customer label in sync once labels arrive
        if (_customerId != null && _customerLabel.isEmpty) _customerLabel = _custLabel[_customerId] ?? '';
      });
      }
    } catch (_) {}
  }

  List<Map<String, dynamic>> _filterCustomers(String q) {
    final list = _customers.where((c) {
      return matchesQuery('${c['shop_name'] ?? ''} ${c['code'] ?? ''}', q);
    }).take(200).toList();
    return list.map((c) => {'id': c['id'], 'label': _custLabel[c['id']] ?? (c['shop_name'] ?? '')}).toList();
  }

  // Customer FILTER for the job list — searches only customers that actually
  // have jobs (populated each build from the in-scope job list).
  List<Map<String, dynamic>> _filterJobCustomers(String q) {
    return _jobCustOptions
        .where((e) => matchesQuery('${e.value} ${e.key}', q))
        .take(200)
        .map((e) => {'id': e.key, 'label': e.value})
        .toList();
  }

  Future<void> _loadCheckpoints() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final rows = await Supabase.instance.client.from('qc_checkpoints').select().eq('org_id', orgId).eq('is_active', true).order('sequence');
      // Only FINAL (job-closing) checkpoints belong at batch posting. In-process
      // checkpoints (stage='in_process') live in the QC Station only. Tolerant of
      // the column being absent — a missing/blank stage counts as 'final'.
      final finals = List<Map<String, dynamic>>.from(rows)
          .where((c) => (c['stage'] as String?) != 'in_process').toList();
      if (mounted) setState(() => _checkpoints = finals);
    } catch (_) {}
  }

  List<Map<String, dynamic>> _filterBoms(String q) {
    final list = _boms.where((b) {
      return matchesQuery('${b['code'] ?? ''} ${b['name'] ?? ''} ${_prodLabel[b['product_id']] ?? ''}', q);
    }).take(200).toList();
    return list.map((b) => {'id': b['id'], 'label': "${b['code'] ?? ''} — ${_prodLabel[b['product_id']] ?? (b['name'] ?? '')}"}).toList();
  }

  Future<void> _loadJobs() async {
    final orgId = _orgId; if (orgId == null) return;
    setState(() => _loadingList = true);
    try {
      final rows = await Supabase.instance.client.from('job_cards').select().eq('org_id', orgId)
          .order('priority', ascending: false).order('created_at', ascending: false).limit(400);
      if (mounted) setState(() { _jobs = List<Map<String, dynamic>>.from(rows); _loadingList = false; });
      _subscribe(orgId);
      _evaluateBuzzer();
    } catch (e) { if (mounted) setState(() => _loadingList = false); }
  }

  // ── Realtime: keep the drawer list in sync with other users' changes ──────
  void _subscribe(String orgId) {
    if (_channel != null) return;
    _channel = Supabase.instance.client
        .channel('job_card_list_$orgId')
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'job_cards',
          filter: PostgresChangeFilter(type: PostgresChangeFilterType.eq, column: 'org_id', value: orgId),
          callback: (_) => _scheduleRefresh(),
        )
        .subscribe((status, [error]) {
      // The socket often drops when a tab is backgrounded; rebuild it so the
      // drawer resumes live sync on return instead of waiting for a refresh.
      if (status == RealtimeSubscribeStatus.channelError ||
          status == RealtimeSubscribeStatus.timedOut ||
          status == RealtimeSubscribeStatus.closed) {
        _scheduleResubscribe();
      }
    });
  }

  void _scheduleResubscribe() {
    if (_resubscribing) return;
    _resubscribing = true;
    Future.delayed(const Duration(seconds: 2), () {
      _resubscribing = false;
      if (!mounted) return;
      final ch = _channel;
      if (ch != null) {
        Supabase.instance.client.removeChannel(ch);
        _channel = null;
      }
      final orgId = _orgId;
      if (orgId != null) {
        _subscribe(orgId);
        _refreshList();
      }
    });
  }

  void _scheduleRefresh() {
    _rtDebounce?.cancel();
    _rtDebounce = Timer(const Duration(milliseconds: 250), _refreshList);
  }

  // Re-pull the drawer list quietly (no spinner). Does NOT touch the open
  // job's editable form — only mirrors the live is_running flag onto it so the
  // header dot / Play-Pause button reflect another user's toggle.
  Future<void> _refreshList() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final rows = await Supabase.instance.client.from('job_cards').select().eq('org_id', orgId)
          .order('priority', ascending: false).order('created_at', ascending: false).limit(400);
      if (!mounted) return;
      final fresh = List<Map<String, dynamic>>.from(rows);
      setState(() {
        _jobs = fresh;
        if (_current != null) {
          final m = fresh.where((j) => j['id'] == _current!['id']);
          if (m.isNotEmpty) {
            _current!['is_running'] = m.first['is_running'];
            _current!['on_floor'] = m.first['on_floor'];
            _current!['on_floor_at'] = m.first['on_floor_at'];
            _current!['floor_finished_at'] = m.first['floor_finished_at'];
          }
        }
      });
      _evaluateBuzzer();
      ref.invalidate(jobAckPendingCountProvider); // keep the nav badge live
    } catch (_) { /* transient; next event or manual action recovers */ }
  }

  // checkpoints applicable to the current job (by product/bom/global)
  List<Map<String, dynamic>> get _jobCheckpoints {
    final list = _checkpoints.where((c) {
      final s = c['scope'] as String? ?? 'global';
      if (s == 'global') return true;
      if (s == 'product') return c['scope_ref'] == _fgId;
      if (s == 'bom') return c['scope_ref'] == _bomId;
      return false;
    }).toList();
    list.sort((a, b) => ((a['sequence'] ?? 0) as int).compareTo((b['sequence'] ?? 0) as int));
    return list;
  }

  // ---------- form ----------
  void _newJob() {
    for (final l in _materials) {
      l.dispose();
    }
    for (final l in _overheads) {
      l.dispose();
    }
    setState(() {
      _current = null; _runs = []; _status = 'queued';
      _date = DateTime.now();
      _bomId = null; _bomLabel = ''; _fgId = null; _fgLabel = ''; _bomBaseQty = 1;
      _openEnded = false;
      _plannedQtyCtrl.text = '1'; _priorityCtrl.text = '0'; _wcCtrl.clear(); _assignedTo = null; _assignedWorkerId = null; _notesCtrl.clear();
      _customerId = null; _customerLabel = '';
      _specBom = null; _specDocs = const [];
      _materials = []; _overheads = []; _baseComps = []; _baseOh = [];
      _origMatSig = ''; _origOhSig = '';
    });
  }

  /// Open a specific job by id (from the global "Open & note" alert) and show
  /// its acknowledge modal. Works whether the job is already in the drawer list
  /// or has to be fetched. Clears the request so it can fire again later.
  Future<void> _openRequestedJob(String id) async {
    ref.read(jobCardOpenRequestProvider.notifier).state = null;
    final inList = _jobs.where((j) => j['id'] == id).toList();
    if (inList.isNotEmpty) {
      _loadJob(inList.first, promptAck: true);
      return;
    }
    try {
      final row = await Supabase.instance.client
          .from('job_cards')
          .select()
          .eq('id', id)
          .maybeSingle();
      if (row != null && mounted) {
        _loadJob(Map<String, dynamic>.from(row as Map), promptAck: true);
      }
    } catch (_) {}
  }

  Future<void> _loadJob(Map<String, dynamic> j, {bool promptAck = false}) async {
    try {
      final client = Supabase.instance.client;
      final mats = await client.from('job_card_materials').select().eq('job_card_id', j['id'] as String).order('line_order');
      final ohs = await client.from('job_card_overheads').select().eq('job_card_id', j['id'] as String).order('line_order');
      final runs = await client.from('job_card_runs').select().eq('job_card_id', j['id'] as String).order('run_no');
      for (final l in _materials) {
        l.dispose();
      }
      for (final l in _overheads) {
        l.dispose();
      }
      _origMatSig = (mats as List).where((r) => r['product_id'] != null)
          .map((r) => '${r['product_id']}:${_trim((r['planned_qty'] as num? ?? r['issued_qty'] as num? ?? 0).toDouble())}').join(';');
      _origOhSig = (ohs as List)
          .map((r) => '${r['cost_type'] ?? 'overhead'}|${(r['description'] as String? ?? '').trim()}|${_trim((r['amount'] as num? ?? 0).toDouble())}').join(';');
      final newMats = (mats as List).map((r) {
        final l = _JobMat();
        l.productId = r['product_id'] as String?;
        l.productLabel = _prodLabel[l.productId] ?? (l.productId ?? '');
        final q = (r['planned_qty'] as num? ?? r['issued_qty'] as num? ?? 0).toDouble();
        if (q != 0) l.qtyCtrl.text = _trim(q);
        return l;
      }).toList();
      final newOh = (ohs as List).map((r) {
        final l = _JobOh(costType: (r['cost_type'] as String?) ?? 'overhead');
        l.descCtrl.text = (r['description'] as String?) ?? '';
        final a = (r['amount'] as num? ?? 0).toDouble();
        if (a != 0) l.amountCtrl.text = _trim(a);
        return l;
      }).toList();
      if (mounted) {
        setState(() {
        _current = j;
        _runs = List<Map<String, dynamic>>.from(runs as List);
        _status = j['status'] as String? ?? 'queued';
        final ds = j['voucher_date'] as String?;
        _date = ds != null ? DateTime.tryParse(ds) ?? DateTime.now() : DateTime.now();
        _bomId = j['bom_id'] as String?;
        _fgId = j['product_id'] as String?;
        _fgLabel = _prodLabel[_fgId] ?? (_fgId ?? '');
        _bomLabel = _bomId != null ? (_boms.firstWhere((b) => b['id'] == _bomId, orElse: () => {})['code'] as String? ?? '') : '';
        _openEnded = (j['is_open_ended'] as bool?) ?? false;
        _plannedQtyCtrl.text = _trim((j['planned_qty'] as num? ?? 1).toDouble());
        _priorityCtrl.text = (j['priority'] ?? 0).toString();
        _wcCtrl.text = j['work_center'] as String? ?? '';
        _assignedTo = j['assigned_to'] as String?;
        _assignedWorkerId = j['assigned_worker_id'] as String?;
        _customerId = j['customer_id'] as String?;
        _customerLabel = _customerId != null ? (_custLabel[_customerId] ?? '') : '';
        _notesCtrl.text = j['notes'] as String? ?? '';
        _materials = newMats; _overheads = newOh;
      });
      }
      _loadSpecs();
      if (promptAck && mounted) _maybeShowAckDialog(j);
    } catch (e) { _snack(friendlyError('Could not load', e)); }
  }

  /// Fetch the BOM's production specs fresh (they may change after the list
  /// was loaded, and an inactive BOM isn't in the list at all).
  Future<void> _loadSpecs() async {
    final id = _bomId;
    if (id == null) { if (mounted) setState(() { _specBom = null; _specDocs = const []; }); return; }
    Map<String, dynamic>? bom;
    try {
      final row = await Supabase.instance.client.from('bom_headers')
          .select('id, code, production_specs, specs_updated_at').eq('id', id).maybeSingle();
      if (row != null) bom = Map<String, dynamic>.from(row);
    } catch (_) {/* specs not set up yet */}
    final docs = await loadBomSpecDocs(id);
    if (!mounted || _bomId != id) return;
    setState(() { _specBom = bom; _specDocs = docs; });
  }

  /// Specs changed after this job was made (or last noted) and it isn't done.
  bool get _specsUpdated {
    final j = _current;
    if (j == null || !_editable) return false;
    final upd = DateTime.tryParse('${_specBom?['specs_updated_at'] ?? ''}');
    if (upd == null) return false;
    final seen = DateTime.tryParse('${j['specs_seen_at'] ?? j['created_at'] ?? ''}');
    return seen == null || upd.isAfter(seen);
  }

  Future<void> _noteSpecs() async {
    final j = _current; if (j == null) return;
    final now = DateTime.now().toUtc().toIso8601String();
    try {
      await Supabase.instance.client.from('job_cards').update({'specs_seen_at': now}).eq('id', j['id'] as String);
      setState(() => j['specs_seen_at'] = now);
      final u = ref.read(currentUserProvider);
      await _logJobAudit('specs_noted', notes: 'Updated production specs noted by ${u?.name ?? 'user'}');
    } catch (e) {
      _snack(e.toString().contains('specs_seen_at')
          ? 'Production specs are not set up yet — run update 385 first.'
          : 'Could not save — please try again.');
    }
  }

  void _pickBom(String bomId) {
    final bom = _boms.firstWhere((b) => b['id'] == bomId, orElse: () => {});
    if (bom.isEmpty) return;
    setState(() {
      _bomId = bomId;
      // Keep the field label — without this the rebuilt field (its key changes
      // with the new _bomId) starts from an empty initialLabel and goes blank.
      _bomLabel = (bom['code'] as String?) ?? (bom['name'] as String?) ?? '';
      _fgId = bom['product_id'] as String?;
      _fgLabel = _prodLabel[_fgId] ?? (_fgId ?? '');
      _bomBaseQty = (bom['output_qty'] as num? ?? 1).toDouble();
      if (_bomBaseQty <= 0) _bomBaseQty = 1;
    });
    _loadBomBase();
    _loadSpecs();
  }

  Future<void> _loadBomBase() async {
    if (_bomId == null) return;
    try {
      final client = Supabase.instance.client;
      final comps = await client.from('bom_components').select().eq('bom_id', _bomId!).order('line_order');
      final ohs = await client.from('bom_overheads').select().eq('bom_id', _bomId!).order('line_order');
      _baseComps = List<Map<String, dynamic>>.from(comps as List);
      _baseOh = List<Map<String, dynamic>>.from(ohs as List);
      _rescale();
    } catch (e) { _snack(friendlyError('BOM load error', e)); }
  }

  void _rescale() {
    // Open-ended: store the recipe PER UNIT (component per 1 finished unit) so
    // each run consumes per_unit × produced regardless of any planned target.
    final scale = _openEnded
        ? (_bomBaseQty > 0 ? 1 / _bomBaseQty : 1)
        : (_bomBaseQty > 0 ? (_plannedQty / _bomBaseQty) : 1);
    for (final l in _materials) {
      l.dispose();
    }
    for (final l in _overheads) {
      l.dispose();
    }
    final nm = _baseComps.map((b) {
      final l = _JobMat();
      l.productId = b['product_id'] as String?;
      l.productLabel = _prodLabel[l.productId] ?? (l.productId ?? '');
      final q = (b['quantity'] as num? ?? 0).toDouble() * scale;
      if (q != 0) l.qtyCtrl.text = _trim(double.parse(q.toStringAsFixed(4)));
      return l;
    }).toList();
    final no = _baseOh.map((b) {
      final l = _JobOh(costType: (b['cost_type'] as String?) ?? 'overhead');
      l.descCtrl.text = (b['description'] as String?) ?? '';
      final a = (b['amount'] as num? ?? 0).toDouble() * scale;
      if (a != 0) l.amountCtrl.text = _trim(double.parse(a.toStringAsFixed(2)));
      return l;
    }).toList();
    if (mounted) setState(() { _materials = nm; _overheads = no; });
  }

  // ---------- save job ----------
  Future<String?> _save({bool silent = false}) async {
    final orgId = _orgId; if (orgId == null) { _snack('Not authenticated'); return null; }
    if (!_editable) { _snack('This job can no longer be edited'); return _current?['id'] as String?; }
    if (_branchId == null) { _snack('No branch selected — pick one in the sidebar'); return null; }
    if (_fgId == null) { _snack('Pick a BOM (sets the finished product)'); return null; }
    if (!_openEnded && _plannedQty <= 0) { _snack('Planned quantity must be greater than 0'); return null; }
    final mats = _materials.where((l) => l.productId != null && l.qty > 0).toList();
    final ohs = _overheads.where((l) => l.amount != 0 || l.descCtrl.text.trim().isNotEmpty).toList();
    final userId = ref.read(currentUserProvider)?.id ?? '';
    final wasNew = _current == null;
    final old = _current;
    setState(() => _saving = true);
    String? resultId;
    try {
      final client = Supabase.instance.client;
      String jId, num;
      final dateStr = DateFormat('yyyy-MM-dd').format(_date);
      final prio = int.tryParse(_priorityCtrl.text.trim()) ?? 0;
      if (_current == null) {
        final ex = await client.from('job_cards').select('job_number').eq('org_id', orgId)
            .like('job_number', '${await VoucherPrefix.of(orgId)}JOB-${_date.year}-%');
        int mx = 0;
        for (final r in (ex as List)) {
          final n = int.tryParse((r['job_number'] as String? ?? '').split('-').last) ?? 0;
          if (n > mx) mx = n;
        }
        num = '${await VoucherPrefix.of(orgId)}JOB-${_date.year}-' + (mx + 1).toString().padLeft(4, '0');
        jId = 'job_' + DateTime.now().millisecondsSinceEpoch.toString();
        await client.from('job_cards').insert({
          'id': jId, 'org_id': orgId, 'branch_id': _branchId, 'job_number': num,
          'voucher_date': dateStr, 'bom_id': _bomId, 'product_id': _fgId,
          'planned_qty': _openEnded ? 0 : _plannedQty, 'is_open_ended': _openEnded,
          'status': 'queued', 'priority': prio, 'is_locked': false,
          'work_center': _wcCtrl.text.trim(), 'assigned_to': _assignedTo, 'assigned_worker_id': _assignedWorkerId, 'notes': _notesCtrl.text.trim(),
          'customer_id': _customerId,
          'created_by': userId, 'created_at': DateTime.now().toUtc().toIso8601String(), 'updated_at': DateTime.now().toUtc().toIso8601String(),
        });
      } else {
        jId = _current!['id'] as String; num = _current!['job_number'] as String? ?? '';
        await client.from('job_cards').update({
          'branch_id': _branchId, 'voucher_date': dateStr, 'bom_id': _bomId, 'product_id': _fgId,
          'planned_qty': _openEnded ? 0 : _plannedQty, 'is_open_ended': _openEnded, 'priority': prio, 'work_center': _wcCtrl.text.trim(),
          'assigned_to': _assignedTo, 'assigned_worker_id': _assignedWorkerId, 'notes': _notesCtrl.text.trim(), 'customer_id': _customerId, 'updated_at': DateTime.now().toUtc().toIso8601String(),
        }).eq('id', jId);
      }
      await client.from('job_card_materials').delete().eq('job_card_id', jId);
      for (var i = 0; i < mats.length; i++) {
        await client.from('job_card_materials').insert({
          'id': jId + '_m' + i.toString(), 'job_card_id': jId,
          'product_id': mats[i].productId, 'planned_qty': mats[i].qty, 'issued_qty': mats[i].qty, 'line_order': i,
        });
      }
      await client.from('job_card_overheads').delete().eq('job_card_id', jId);
      for (var i = 0; i < ohs.length; i++) {
        await client.from('job_card_overheads').insert({
          'id': jId + '_o' + i.toString(), 'job_card_id': jId,
          'cost_type': ohs[i].costType, 'description': ohs[i].descCtrl.text.trim(), 'amount': ohs[i].amount, 'line_order': i,
        });
      }
      resultId = jId;
      final updated = await client.from('job_cards').select().eq('id', jId).single();
      if (mounted) setState(() => _current = updated);
      if (wasNew) {
        await _logJobAudit('created', notes: 'Planned qty ${_trim(_plannedQty)} · BOM ${_bomCode(_bomId)}');
      } else if (!silent) {
        final note = _describeSaveChanges(old!, mats, ohs, dateStr, prio);
        if (note.isNotEmpty) await _logJobAudit('updated', notes: note);
      }
      if (!silent) _snack('Job $num saved');
      await _loadJobs();
    } catch (e) { _snack('Save failed: ' + e.toString()); }
    if (mounted) setState(() => _saving = false);
    return resultId;
  }

  /// Materials are consumed from stock when a batch posts. Returns a message if
  /// any component's on-hand at the branch is short of what producing [produced]
  /// units would consume, else null. Consumption per unit = recipe qty per unit
  /// (open-ended recipes are already per-unit; fixed recipes hold the whole
  /// planned qty, so per-unit = qty / planned).
  Future<String?> _batchShortage(double produced) async {
    final orgId = _orgId, branch = _branchId;
    if (orgId == null || branch == null || produced <= 0) return null;
    final planned = _plannedQty;
    final need = <String, double>{};
    for (final l in _materials) {
      if (l.productId == null || l.qty <= 0) continue;
      final perUnit = _openEnded ? l.qty : (planned > 0 ? l.qty / planned : l.qty);
      need[l.productId!] = (need[l.productId!] ?? 0) + perUnit * produced;
    }
    if (need.isEmpty) return null;
    try {
      final rows = await Supabase.instance.client.from('inventory_stock')
          .select('product_id, quantity')
          .eq('org_id', orgId).eq('branch_id', branch)
          .inFilter('product_id', need.keys.toList());
      final oh = <String, double>{};
      for (final s in rows as List) {
        final pid = s['product_id'] as String;
        oh[pid] = (oh[pid] ?? 0) + ((s['quantity'] as num?)?.toDouble() ?? 0);
      }
      final short = <String>[];
      need.forEach((pid, req) {
        final have = oh[pid] ?? 0;
        if (have + 1e-9 < req) short.add('• ${_prodLabel[pid] ?? pid}: need ${_trim(req)}, have ${_trim(have)}');
      });
      if (short.isNotEmpty) return 'Not enough stock to post this batch:\n' + short.join('\n');
      return null;
    } catch (e) { return 'Stock check failed: $e'; }
  }

  // ---------- produce a batch ----------
  Future<void> _produceBatch() async {
    if (_current == null) { _snack('Save the job first'); return; }
    if (_branchId == null) { _snack('No branch selected'); return; }
    // The batch consumes components from — and lands finished goods in — the
    // sidebar-selected branch. If that isn't the job's own branch, production
    // would move stock in the wrong branch (the job list isn't branch-filtered).
    final jobBranch = _current!['branch_id'] as String?;
    if (jobBranch != null && jobBranch != _branchId) {
      _snack('This job belongs to a different branch than the one selected in the sidebar — switch to the job’s branch before producing.');
      return;
    }
    final jobId = _current!['id'] as String;
    final producedCtrl = TextEditingController();
    final rejectedCtrl = TextEditingController(text: '0');
    final totalJobOh = _overheads.fold(0.0, (s, l) => s + l.amount);
    final planned = _plannedQty;
    // Overhead defaults to the PRO-RATA share of the job's total overhead for
    // the batch quantity (e.g. 10 of 100 planned => 10% of overhead). The user
    // can still override it; once they do, we stop auto-updating.
    final ohCtrl = TextEditingController();
    bool ohManual = false;
    double proRataOh(double producedQty) =>
        (planned > 0) ? totalJobOh * (producedQty / planned) : 0;
    final checks = _jobCheckpoints;
    final Map<String, bool> results = {for (final c in checks) c['id'] as String: false};
    bool saving = false;
    // Batch & warranty tracking: which component batches this batch uses.
    final btOn = await BatchTracking.isOn(_orgId);
    final picks = <String, String>{};
    final compNames = <String, String>{
      for (final m in _materials) if (m.productId != null) m.productId!: m.productLabel,
    };
    if (!mounted) return;

    await showDialog(context: context, builder: (_) => StatefulBuilder(builder: (dCtx, setS) {
      final produced = double.tryParse(producedCtrl.text) ?? 0;
      final rejected = double.tryParse(rejectedCtrl.text) ?? 0;
      final accepted = (produced - rejected).clamp(0, double.infinity);
      final gatingOk = checks.where((c) => (c['is_gating'] as bool?) ?? true).every((c) => results[c['id']] == true);
      final canPost = produced > 0 && rejected >= 0 && rejected <= produced && gatingOk && !saving;
      return AlertDialog(
        title: const Text('Produce a batch'),
        content: SizedBox(width: 480, child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(_openEnded ? 'Open-ended job · made so far: ${_trim(_producedQty)}' : 'Remaining on job: ${_trim(_leftQty)}',
              style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
          const SizedBox(height: 12),
          Row(children: [
            Expanded(child: TextField(controller: producedCtrl, keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
              decoration: const InputDecoration(labelText: 'Produced qty *', isDense: true),
              onChanged: (v) {
                if (!ohManual) {
                  final pq = double.tryParse(v) ?? 0;
                  ohCtrl.text = _trim(proRataOh(pq));
                }
                setS(() {});
              })),
            const SizedBox(width: 10),
            Expanded(child: TextField(controller: rejectedCtrl, keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
              decoration: const InputDecoration(labelText: 'Rejected', isDense: true), onChanged: (_) => setS(() {}))),
          ]),
          const SizedBox(height: 6),
          Text('Accepted into stock: ${_trim(accepted.toDouble())}', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
          if (btOn && compNames.isNotEmpty && _orgId != null)
            ComponentBatchPicker(key: const ValueKey('bt_picker'), orgId: _orgId!, branchId: _branchId,
                components: compNames, picks: picks),
          if (_canViewCost) ...[
            const SizedBox(height: 12),
            TextField(controller: ohCtrl, keyboardType: TextInputType.number,
              readOnly: !_canEditCost,
              inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
              onChanged: _canEditCost ? (_) => ohManual = true : null,
              decoration: InputDecoration(
                labelText: 'Labor & overhead for this batch', isDense: true,
                filled: !_canEditCost,
                fillColor: _canEditCost ? null : AppTheme.background,
                helperText: _canEditCost
                  ? 'Defaults to pro-rata share of job overhead (${_trim(totalJobOh)} total). Editable.'
                  : 'Pro-rata share of job overhead. Only a master admin can change this.',
                helperStyle: const TextStyle(fontSize: 10))),
          ],
          const SizedBox(height: 16),
          Row(children: [
            const Text('QC Checkpoints', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
            const SizedBox(width: 8),
            if (checks.isEmpty) const Text('none configured', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
          ]),
          const SizedBox(height: 6),
          for (final c in checks) Padding(padding: const EdgeInsets.symmetric(vertical: 2), child: Row(children: [
            Expanded(child: Row(children: [
              Flexible(child: Text(c['name'] as String? ?? '-', style: const TextStyle(fontSize: 13), overflow: TextOverflow.ellipsis)),
              const SizedBox(width: 6),
              if ((c['is_gating'] as bool?) ?? true) Container(padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(color: Colors.deepOrange.withOpacity(0.12), borderRadius: BorderRadius.circular(3)),
                child: const Text('gating', style: TextStyle(fontSize: 9, color: Colors.deepOrange, fontWeight: FontWeight.w700))),
            ])),
            ToggleButtons(
              isSelected: [results[c['id']] == true, results[c['id']] == false],
              onPressed: (i) => setS(() => results[c['id'] as String] = i == 0),
              constraints: const BoxConstraints(minHeight: 28, minWidth: 52),
              borderRadius: BorderRadius.circular(6),
              selectedColor: Colors.white,
              fillColor: results[c['id']] == true ? Colors.green : Colors.red,
              children: const [Text('Pass', style: TextStyle(fontSize: 11)), Text('Fail', style: TextStyle(fontSize: 11))],
            ),
          ])),
          if (checks.any((c) => (c['is_gating'] as bool?) ?? true) && !gatingOk)
            const Padding(padding: EdgeInsets.only(top: 8), child: Text('All gating checkpoints must pass to post this batch.', style: TextStyle(fontSize: 11, color: Colors.deepOrange))),
        ]))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dCtx), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary),
            onPressed: canPost ? () async {
              // Re-entrancy guard MUST flip before the first await, or a quick
              // double-tap (common on floor tablets) fires this twice during the
              // shortage check and posts two batches with the same run number.
              if (saving) return;
              setS(() => saving = true);
              final shortage = await _batchShortage(produced);
              if (shortage != null) {
                setS(() => saving = false);
                if (dCtx.mounted) ScaffoldMessenger.of(dCtx).showSnackBar(SnackBar(content: Text(shortage), behavior: SnackBarBehavior.floating));
                return;
              }
              final runId = 'jrun_' + DateTime.now().millisecondsSinceEpoch.toString();
              try {
                final client = Supabase.instance.client;
                final orgId = _orgId!; final userId = ref.read(currentUserProvider)?.id ?? '';
                final nextNo = (_runs.fold<int>(0, (m, r) => ((r['run_no'] ?? 0) as int) > m ? (r['run_no'] as int) : m)) + 1;
                final dateStr = DateFormat('yyyy-MM-dd').format(DateTime.now());
                await client.from('job_card_runs').insert({
                  'id': runId, 'org_id': orgId, 'branch_id': _branchId, 'job_card_id': jobId,
                  'run_no': nextNo, 'run_date': dateStr, 'produced_qty': produced, 'rejected_qty': rejected,
                  'overhead_amount': double.tryParse(ohCtrl.text) ?? 0, 'status': 'draft',
                  'operator_id': userId, 'created_by': userId, 'created_at': DateTime.now().toUtc().toIso8601String(),
                });
                // record per-checkpoint QC results for this run
                int qi = 0;
                for (final c in checks) {
                  await client.from('qc_inspections').insert({
                    'id': 'qc_' + DateTime.now().millisecondsSinceEpoch.toString() + '_' + (qi++).toString(),
                    'org_id': orgId, 'branch_id': _branchId, 'source_type': 'job_run', 'source_id': runId,
                    'run_id': runId, 'job_card_id': jobId, 'checkpoint_id': c['id'], 'checkpoint_name': c['name'],
                    'product_id': _fgId, 'inspected_qty': produced, 'accepted_qty': accepted, 'rejected_qty': rejected,
                    'result': results[c['id']] == true ? 'pass' : 'fail', 'disposition': rejected == 0 ? 'accept' : (accepted == 0 ? 'reject' : 'partial'),
                    'inspector_id': userId, 'inspected_at': DateTime.now().toUtc().toIso8601String(),
                  });
                }
                final res = await client.rpc('post_job_run', params: {'p_run_id': runId});
                if (dCtx.mounted) Navigator.pop(dCtx);
                _snack(res?.toString() ?? 'Batch posted');
                // Batch tracking: record component batches, make serials / cartons.
                Map<String, dynamic>? made;
                if (btOn) {
                  final jobNo = _current?['job_number'] as String? ?? '';
                  made = await BatchTracking.afterProduction(
                    sourceType: 'job_run', sourceId: runId,
                    sourceNumber: jobNo.isEmpty ? 'R$nextNo' : '$jobNo-R$nextNo',
                    productId: _fgId, qty: accepted.toDouble(), branchId: _branchId,
                    date: DateTime.tryParse(dateStr), picks: picks,
                    fallback: [
                      for (final m in _materials)
                        if (m.productId != null && m.qty > 0)
                          {'product_id': m.productId, 'qty': planned > 0 ? m.qty * produced / planned : m.qty},
                    ],
                  );
                }
                final updated = await client.from('job_cards').select().eq('id', jobId).single();
                await _loadJobs();
                await _loadJob(updated);
                // Serial products: unit + carton labels for the serials just made.
                if (mounted && made?['tracking'] == 'serial' && ((made?['serials'] as List?)?.isNotEmpty ?? false)) {
                  final jobNo = _current?['job_number'] as String? ?? '';
                  await BatchTracking.printSerialLabels(context, made,
                      productName: (_fgId != null ? _prodName[_fgId] : null) ?? _fgLabel,
                      date: DateTime.tryParse(dateStr), batch: jobNo.isEmpty ? 'R$nextNo' : '$jobNo-R$nextNo', ask: true);
                } else
                // Offer labels for the good units (Admin Settings can switch this off).
                if (mounted && accepted > 0 && await askLabelsAfterProduction(_orgId)) {
                  final run = _runs.firstWhere((r) => r['id'] == runId,
                      orElse: () => {'run_no': nextNo, 'run_date': dateStr, 'produced_qty': produced, 'accepted_qty': accepted});
                  if (mounted) await _printRunLabels(run, ask: true);
                }
              } catch (e) {
                try {
                  await Supabase.instance.client.from('qc_inspections').delete().eq('run_id', runId);
                  await Supabase.instance.client.from('job_card_runs').delete().eq('id', runId);
                } catch (_) {}
                setS(() => saving = false);
                if (dCtx.mounted) ScaffoldMessenger.of(dCtx).showSnackBar(SnackBar(content: Text('Post failed: $e')));
              }
            } : null,
            child: saving ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)) : const Text('Post Batch'),
          ),
        ],
      );
    }));
  }

  // Open-ended jobs have no target, so they never complete on their own — the
  // user closes them when production is done. Status-only, like Finish short.
  Future<void> _closeOpenEnded() async {
    if (_current == null) return;
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Close this job?'),
      content: Text('${_trim(_producedQty)} made in ${_runs.where((r) => r['status'] == 'posted').length} batch(es). '
          'Closing marks the job completed — no more batches can be posted. No stock or ledger change.',
          style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary),
            child: const Text('Close job')),
      ],
    ));
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      await Supabase.instance.client.from('job_cards').update({
        'status': 'completed', 'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _current!['id']);
      await _logJobAudit('closed', notes: 'Open-ended job closed — ${_trim(_producedQty)} made');
      _snack('Job closed');
      final updated = await Supabase.instance.client.from('job_cards').select().eq('id', _current!['id']).single();
      await _loadJobs();
      await _loadJob(updated);
    } catch (e) {
      _snack(friendlyError('Could not close', e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // Close a job as completed with produced < planned (e.g. material ran out).
  // Status-only: no stock/GL movement — batches already posted what was made.
  Future<void> _finishShort() async {
    if (_current == null) return;
    final reasonCtrl = TextEditingController();
    final ok = await showDialog<bool>(context: context, builder: (ctx) => StatefulBuilder(builder: (ctx, setS) {
      final valid = reasonCtrl.text.trim().isNotEmpty;
      return AlertDialog(
        title: const Text('Finish job short?'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Produced ${_trim(_producedQty)} of ${_trim(_plannedQty)} planned. The remaining ${_trim(_leftQty)} will not be produced. This only closes the job — no stock or ledger change.',
              style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
          const SizedBox(height: 12),
          TextField(controller: reasonCtrl, autofocus: true, maxLines: 2,
            decoration: const InputDecoration(labelText: 'Reason (required)', border: OutlineInputBorder(), isDense: true),
            onChanged: (_) => setS(() {})),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: valid ? () => Navigator.pop(ctx, true) : null,
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary),
            child: const Text('Finish short')),
        ],
      );
    }));
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      final userId = ref.read(currentUserProvider)?.id;
      await Supabase.instance.client.from('job_cards').update({
        'status': 'completed', 'closed_short': true, 'short_reason': reasonCtrl.text.trim(),
        'short_closed_by': userId, 'short_closed_at': DateTime.now().toUtc().toIso8601String(),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _current!['id']);
      await _logJobAudit('closed_short', notes: 'Produced ${_trim(_producedQty)}/${_trim(_plannedQty)} — ${reasonCtrl.text.trim()}');
      _snack('Job closed short');
      final updated = await Supabase.instance.client.from('job_cards').select().eq('id', _current!['id']).single();
      await _loadJobs();
      await _loadJob(updated);
    } catch (e) {
      _snack('Could not close: ${e.toString().split('\n').first}');
    }
    if (mounted) setState(() => _busy = false);
  }

  // Labels for a posted batch: product, its barcode (else SKU), batch number
  // (JOB-…-R#) and the batch date. Copies default to the accepted quantity.
  Future<void> _printRunLabels(Map<String, dynamic> run, {bool ask = false}) async {
    final pid = _fgId;
    final name = (pid != null ? _prodName[pid] : null) ?? _fgLabel;
    final code = pid != null ? _prodCode[pid] : null;
    final jobNo = _current?['job_number'] as String? ?? '';
    final d = DateTime.tryParse('${run['run_date'] ?? ''}');
    // Serial products: reprint the batch's own serial + carton labels.
    if (run['id'] is String && await BatchTracking.isOn(_orgId)) {
      final made = await BatchTracking.madeBy('job_run', run['id'] as String);
      if (made != null && mounted) {
        await BatchTracking.printSerialLabels(context, made, productName: name, date: d,
            batch: jobNo.isEmpty ? 'R${run['run_no']}' : '$jobNo-R${run['run_no']}', ask: ask);
        return;
      }
    }
    if (!mounted) return;
    final accepted = (run['accepted_qty'] as num? ?? run['produced_qty'] as num? ?? 0).toDouble();
    await showLabelPrintDialog(
      context,
      title: ask ? 'Print labels for batch R${run['run_no']}?' : 'Labels · $jobNo R${run['run_no']}',
      items: [LabelData(
        name: name,
        code: (code ?? '').isEmpty ? null : code,
        batch: jobNo.isEmpty ? 'R${run['run_no']}' : '$jobNo-R${run['run_no']}',
        date: d == null ? null : DateFormat('dd/MM/yyyy').format(d),
      )],
      defaultCopies: accepted > 0 ? accepted.ceil() : 1,
    );
  }

  Future<void> _voidRun(Map<String, dynamic> run) async {
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Void this batch?'),
      content: Text('Batch R${run['run_no']} will be reversed — materials returned, its finished goods removed, GL reversed.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.pop(ctx, true), style: ElevatedButton.styleFrom(backgroundColor: Colors.red), child: const Text('Void')),
      ],
    ));
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      final userId = ref.read(currentUserProvider)?.id;
      final res = await Supabase.instance.client.rpc('void_job_run', params: {'p_run_id': run['id'], 'p_user': userId});
      _snack(res?.toString() ?? 'Batch voided');
      final updated = await Supabase.instance.client.from('job_cards').select().eq('id', _current!['id'] as String).single();
      await _loadJobs();
      await _loadJob(updated);
    } catch (e) { _snack(friendlyError('Void failed', e)); }
    if (mounted) setState(() => _busy = false);
  }

  bool get _isAdminTier {
    final r = ref.read(currentUserProvider)?.role;
    return r == WebUserRole.admin || r == WebUserRole.masterAdmin || r == WebUserRole.superAdmin;
  }

  // Costing visibility. Admins/master admins always see prices. When the org
  // has turned ON price restriction (Admin Settings → Manufacturing), only the
  // explicitly-selected users see prices — everyone else gets the internal,
  // no-price copy. When restriction is OFF, the old 'production_cost' report
  // grant governs visibility (backward compatible).
  // Editing cost (per-batch labor & overhead) stays master-admin only.
  bool get _canViewCost {
    final role = ref.read(currentUserProvider)?.role;
    if (role == WebUserRole.admin ||
        role == WebUserRole.masterAdmin ||
        role == WebUserRole.superAdmin) {
      return true;
    }
    if (_priceRestrict) {
      final uid = ref.read(currentUserProvider)?.id;
      return uid != null && _priceUserIds.contains(uid);
    }
    return ref.read(accessSyncProvider)?.canViewReport('production_cost') ?? false;
  }
  bool get _canEditCost => ref.read(currentUserProvider)?.role == WebUserRole.masterAdmin;

  // ── New-job alert / acknowledgement ──────────────────────────────────────
  Future<void> _loadAckSetting() async {
    final orgId = _orgId;
    if (orgId == null) return;
    try {
      final row = await Supabase.instance.client
          .from('app_config')
          .select('value')
          .eq('org_id', orgId)
          .eq('key', 'org.job_ack_flow')
          .maybeSingle();
      final on = (row?['value'] as String?)?.trim() == 'true';
      if (mounted) setState(() => _ackFlowEnabled = on);
    } catch (_) {/* default off */}
  }

  Future<void> _loadPriceSetting() async {
    final orgId = _orgId;
    if (orgId == null) return;
    try {
      final rows = await Supabase.instance.client
          .from('app_config')
          .select('key, value')
          .eq('org_id', orgId)
          .inFilter('key', ['org.job_card_price_restrict', 'org.job_card_price_users']);
      bool restrict = false;
      Set<String> users = {};
      for (final r in (rows as List)) {
        final k = r['key'] as String?;
        final v = (r['value'] as String?)?.trim() ?? '';
        if (k == 'org.job_card_price_restrict') restrict = v == 'true';
        if (k == 'org.job_card_price_users') {
          users = v.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toSet();
        }
      }
      if (mounted) setState(() { _priceRestrict = restrict; _priceUserIds = users; });
    } catch (_) {/* default: unrestricted */}
  }

  /// Decide whether the buzzer should be running, and buzz immediately when a
  /// brand-new un-acknowledged job appears. Called after every list refresh.
  void _evaluateBuzzer() {
    // The app-global alert (mounted in the shell) owns the buzzer so it fires on
    // every screen. Stand down here to avoid the alarm double-playing. The
    // drawer's blinker, Completed section and acknowledge modal are unaffected.
    if (GlobalJobAlert.isActive || !_ackFlowEnabled) {
      _disarmBuzzer();
      _prevUnackedIds = {};
      return;
    }
    final ids = _buzzableJobs.map((j) => j['id'] as String).toSet();
    final justArrived = ids.difference(_prevUnackedIds).isNotEmpty;
    _prevUnackedIds = ids;
    if (ids.isEmpty) {
      _disarmBuzzer();
      return;
    }
    if (_buzzTimer == null) {
      // Not armed yet: start the cycle (buzz now, then every 5 minutes).
      _buzzOnce();
      _buzzTimer = Timer.periodic(const Duration(minutes: 5), (_) {
        if (_ackFlowEnabled && _buzzableJobs.isNotEmpty) {
          _buzzOnce();
        } else {
          _disarmBuzzer();
        }
      });
    } else if (justArrived) {
      // Already armed but a new job just came in — buzz right away.
      _buzzOnce();
    }
  }

  void _disarmBuzzer() {
    _buzzTimer?.cancel();
    _buzzTimer = null;
    _buzzStopTimer?.cancel();
    _buzzStopTimer = null;
    try { _buzzEl?.pause(); } catch (_) {}
  }

  /// A loud, long alarm: a ~1s klaxon clip looped for ~22 seconds. The clip is
  /// synthesised once as a WAV data-URI so no asset is needed.
  void _buzzOnce() {
    try {
      if (_buzzUri.isEmpty) _buzzUri = _buildBuzzerWav();
      final el = (_buzzEl ??= html.AudioElement()
        ..loop = true
        ..volume = 1.0);
      if (el.src != _buzzUri) el.src = _buzzUri;
      el.currentTime = 0;
      // play() may reject until the user has interacted with the page; that's
      // fine — the next 5-minute tick (after any click) will sound.
      el.play();
      _buzzStopTimer?.cancel();
      _buzzStopTimer = Timer(const Duration(seconds: 22), () {
        try { _buzzEl?.pause(); } catch (_) {}
      });
    } catch (_) {}
  }

  /// Build a 1-second 16-bit-mono WAV of an alternating two-tone klaxon and
  /// return it as a base64 data URI.
  String _buildBuzzerWav() {
    const sr = 11025; // sample rate
    const n = sr; // 1 second
    final samples = Int16List(n);
    for (var i = 0; i < n; i++) {
      final t = i / sr;
      // Switch tone every 0.15s (klaxon feel).
      final hi = (((t * 1000) ~/ 150) % 2) == 0;
      final f = hi ? 900.0 : 640.0;
      final phase = (t * f) % 1.0;
      samples[i] = (phase < 0.5 ? 26000 : -26000); // loud square wave
    }
    final pcm = samples.buffer.asUint8List();
    final dataLen = pcm.length;
    final header = ByteData(44);
    void s4(int off, String s) {
      for (var i = 0; i < 4; i++) {
        header.setUint8(off + i, s.codeUnitAt(i));
      }
    }
    s4(0, 'RIFF');
    header.setUint32(4, 36 + dataLen, Endian.little);
    s4(8, 'WAVE');
    s4(12, 'fmt ');
    header.setUint32(16, 16, Endian.little);      // PCM chunk size
    header.setUint16(20, 1, Endian.little);       // audio format = PCM
    header.setUint16(22, 1, Endian.little);       // channels = 1
    header.setUint32(24, sr, Endian.little);      // sample rate
    header.setUint32(28, sr * 2, Endian.little);  // byte rate
    header.setUint16(32, 2, Endian.little);       // block align
    header.setUint16(34, 16, Endian.little);      // bits per sample
    s4(36, 'data');
    header.setUint32(40, dataLen, Endian.little);
    final out = Uint8List(44 + dataLen);
    out.setRange(0, 44, header.buffer.asUint8List());
    out.setRange(44, 44 + dataLen, pcm);
    return 'data:audio/wav;base64,${base64Encode(out)}';
  }

  /// First user to click "Noted" stamps the acknowledgement for everyone; the
  /// realtime job_cards update silences every other open screen's buzzer.
  Future<void> _acknowledgeJob({bool thenPrint = false}) async {
    final job = _current;
    final jid = job?['id'] as String?;
    if (jid == null) return;
    // Already noted? Just print (if asked) and make sure our buzzer is quiet.
    if (job!['acknowledged_at'] != null) {
      _disarmBuzzer();
      if (thenPrint) _printJobCard(withPrices: false); // Note & Print = internal shop-floor copy (no prices)
      return;
    }
    final u = ref.read(currentUserProvider);
    final nowIso = DateTime.now().toUtc().toIso8601String();
    try {
      // Only the first ack wins (guard on acknowledged_at IS NULL).
      await Supabase.instance.client
          .from('job_cards')
          .update({
            'acknowledged_at': nowIso,
            'acknowledged_by': u?.id,
            'acknowledged_by_name': u?.name,
          })
          .eq('id', jid)
          .filter('acknowledged_at', 'is', null);
      job['acknowledged_at'] = nowIso;
      job['acknowledged_by'] = u?.id;
      job['acknowledged_by_name'] = u?.name;
      final idx = _jobs.indexWhere((j) => j['id'] == jid);
      if (idx >= 0) {
        _jobs[idx]['acknowledged_at'] = nowIso;
        _jobs[idx]['acknowledged_by_name'] = u?.name;
      }
      await _logJobAudit('acknowledged', notes: 'Noted by ${u?.name ?? 'user'}');
      await _loadJobAudit(jid);
    } catch (_) {/* transient; realtime will still reconcile */}
    _disarmBuzzer();
    ref.invalidate(jobAckPendingCountProvider); // refresh the Manufacturing badge
    if (mounted) setState(() {});
    if (thenPrint) _printJobCard(withPrices: false); // Note & Print = internal shop-floor copy (no prices)
  }

  /// When an un-acknowledged job is opened, prompt the opener to note it.
  void _maybeShowAckDialog(Map<String, dynamic> job) {
    if (!_jobNeedsMyAck(job)) return; // off, already noted, done, or mine
    if (_ackDialogOpen) return;
    _ackDialogOpen = true;
    final title = (job['job_number'] as String?) ?? 'New job';
    final prod = _prodLabel[job['product_id']] ?? '';
    showDialog(
      context: context,
      // Hard to bypass: no barrier-tap dismiss and no back-button escape — the
      // user must acknowledge (Noted / Note & Print) to clear it.
      barrierDismissible: false,
      builder: (ctx) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: Row(children: const [
            Icon(Icons.notifications_active, color: Colors.deepOrange, size: 22),
            SizedBox(width: 8),
            Expanded(child: Text('New job — acknowledge')),
          ]),
          content: Text(
              'Job $title${prod.isEmpty ? '' : ' — $prod'} needs acknowledgement.\n\n'
              'Click Noted so the team knows it has been seen. This stops the alert '
              'for everyone and records who acknowledged it (and when).'),
          actions: [
            OutlinedButton.icon(
              icon: const Icon(Icons.print_outlined, size: 16),
              label: const Text('Note & Print'),
              onPressed: () {
                Navigator.pop(ctx);
                _acknowledgeJob(thenPrint: true);
              },
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                  backgroundColor: AppTheme.primary, foregroundColor: Colors.white),
              onPressed: () {
                Navigator.pop(ctx);
                _acknowledgeJob();
              },
              child: const Text('Noted'),
            ),
          ],
        ),
      ),
    ).whenComplete(() => _ackDialogOpen = false);
  }

  Future<void> _logJobAudit(String action, {String? notes}) async {
    final jid = _current?['id'] as String?;
    if (jid == null) return;
    try {
      final u = ref.read(currentUserProvider);
      await Supabase.instance.client.from('job_card_audit_trail').insert({
        'id': 'jca_' + DateTime.now().millisecondsSinceEpoch.toString() + '_' + (_auditSeq++).toString(),
        'job_card_id': jid,
        'action': action,
        'performed_by': u?.id,
        'performed_by_name': u?.name,
        'notes': notes,
      });
    } catch (_) {}
  }

  Future<void> _loadJobAudit(String jobId) async {
    try {
      final rows = await Supabase.instance.client.from('job_card_audit_trail')
          .select().eq('job_card_id', jobId).order('performed_at', ascending: false);
      if (mounted) setState(() => _auditTrail = List<Map<String, dynamic>>.from(rows as List));
    } catch (_) {
      if (mounted) setState(() => _auditTrail = []);
    }
  }

  /// QC History for this job — every recorded QC inspection (station taps +
  /// batch-post checks), summarised per checkpoint and listed newest-first.
  /// Scales to hundreds: a virtualised list + per-checkpoint count chips.
  Future<void> _showQcHistory() async {
    final job = _current;
    final jid = job?['id'] as String?;
    if (job == null || jid == null) return;
    List<Map<String, dynamic>> rows = [];
    try {
      final res = await Supabase.instance.client.from('qc_inspections')
          .select('checkpoint_name, inspector_name, inspector_id, seq_no, inspected_at, result, source_type')
          .eq('job_card_id', jid)
          .order('inspected_at', ascending: false)
          .limit(2000);
      rows = List<Map<String, dynamic>>.from(res as List);
    } catch (e) { _snack(friendlyError('QC history error', e)); return; }

    final counts = <String, int>{};
    for (final r in rows) {
      final k = (r['checkpoint_name'] ?? '?') as String;
      counts[k] = (counts[k] ?? 0) + 1;
    }
    if (!mounted) return;
    await showDialog(context: context, builder: (ctx) => Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640, maxHeight: 640),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(padding: const EdgeInsets.fromLTRB(20, 14, 8, 6), child: Row(children: [
            Expanded(child: Text('QC History — ${job['job_number'] ?? ''}', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800))),
            IconButton(icon: const Icon(Icons.close, size: 20), onPressed: () => Navigator.pop(ctx)),
          ])),
          if (counts.isNotEmpty) Padding(padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
            child: Wrap(spacing: 8, runSpacing: 8, children: [
              for (final e in counts.entries)
                Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(color: AppTheme.primary.withOpacity(0.08), borderRadius: BorderRadius.circular(20)),
                  child: Text('${e.key}: ${e.value}', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700))),
            ])),
          const Divider(height: 1),
          Expanded(child: rows.isEmpty
            ? const Center(child: Text('No QC recorded for this job yet.', style: TextStyle(color: AppTheme.textSecondary)))
            : ListView.separated(
                itemCount: rows.length,
                separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (_, i) {
                  final r = rows[i];
                  final ts = DateTime.tryParse((r['inspected_at'] ?? '').toString())?.toLocal();
                  final when = ts != null ? DateFormat(orgTime('d MMM yyyy  HH:mm')).format(ts) : '';
                  final who = ((r['inspector_name'] ?? r['inspector_id']) as String?) ?? '';
                  final seq = r['seq_no'];
                  final pass = (r['result'] ?? 'pass') == 'pass';
                  final src = (r['source_type'] ?? '') == 'job_run' ? 'batch' : 'station';
                  return ListTile(dense: true,
                    leading: Icon(pass ? Icons.check_circle : Icons.cancel, size: 18, color: pass ? Colors.green : Colors.red),
                    title: Text('${r['checkpoint_name'] ?? ''}${seq != null ? '  #$seq' : ''}', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                    subtitle: Text('$who  ·  $src', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                    trailing: Text(when, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                  );
                },
              )),
          Padding(padding: const EdgeInsets.all(10), child: Align(alignment: Alignment.centerRight,
            child: Text('${rows.length} record(s)${rows.length >= 2000 ? ' — latest 2000' : ''}',
                style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)))),
        ]),
      ),
    ));
  }

  Future<void> _openAuditTrail() async {
    final jid = _current?['id'] as String?;
    if (jid == null) return;
    await _loadJobAudit(jid);
    if (mounted) _showJobAuditTrail();
  }

  IconData _auditIcon(String a) {
    switch (a) {
      case 'created': return Icons.add_circle_outline;
      case 'updated': return Icons.edit_outlined;
      case 'started': return Icons.play_circle_outline;
      case 'paused': return Icons.pause_circle_outline;
      case 'batch_posted': return Icons.inventory_2_outlined;
      case 'batch_voided': return Icons.undo;
      case 'completed': return Icons.check_circle_outline;
      case 'acknowledged': return Icons.notifications_active_outlined;
      case 'specs_noted': return Icons.assignment_turned_in_outlined;
      default: return Icons.circle_outlined;
    }
  }

  Color _auditColor(String a) {
    switch (a) {
      case 'created': return Colors.blue;
      case 'updated': return Colors.orange;
      case 'started': return Colors.green;
      case 'paused': return Colors.deepOrange;
      case 'batch_posted': return Colors.teal;
      case 'batch_voided': return Colors.red;
      case 'completed': return Colors.green.shade700;
      case 'acknowledged': return Colors.orange.shade800;
      case 'specs_noted': return Colors.amber.shade800;
      default: return Colors.grey;
    }
  }

  void _showJobAuditTrail() {
    showDialog(context: context, builder: (ctx) => Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520, maxHeight: 560),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(padding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
            child: Row(children: [
              const Icon(Icons.history, size: 20), const SizedBox(width: 8),
              const Text('Audit Trail', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              const Spacer(),
              IconButton(icon: const Icon(Icons.close, size: 20), onPressed: () => Navigator.pop(ctx)),
            ])),
          const Divider(height: 1),
          Flexible(child: _auditTrail.isEmpty
            ? const Padding(padding: EdgeInsets.all(28), child: Center(child: Text('No history yet', style: TextStyle(color: Colors.grey))))
            : ListView.separated(
                shrinkWrap: true, padding: const EdgeInsets.all(8),
                itemCount: _auditTrail.length,
                separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (_, i) {
                  final e = _auditTrail[i];
                  final a = e['action'] as String? ?? '';
                  final label = a.isEmpty ? '' : (a[0].toUpperCase() + a.substring(1)).replaceAll('_', ' ');
                  final who = e['performed_by_name'] as String? ?? 'Unknown';
                  final notes = e['notes'] as String?;
                  DateTime? ts; try { ts = DateTime.parse(e['performed_at'] as String).toLocal(); } catch (_) {}
                  final when = ts != null ? DateFormat(orgTime('d MMM yyyy, h:mm a')).format(ts) : '';
                  final changes = (notes != null && notes.isNotEmpty)
                      ? notes.split(' · ').where((s) => s.trim().isNotEmpty).toList()
                      : <String>[];
                  return Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Padding(padding: const EdgeInsets.only(top: 1, right: 10), child: Icon(_auditIcon(a), color: _auditColor(a), size: 19)),
                      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(children: [
                          Text(label, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
                          const Spacer(),
                          Text(when, style: const TextStyle(fontSize: 11, color: Colors.grey)),
                        ]),
                        const SizedBox(height: 1),
                        Text(who, style: const TextStyle(fontSize: 11, color: Colors.grey)),
                        if (changes.isNotEmpty) Padding(
                          padding: const EdgeInsets.only(top: 5),
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start,
                            children: changes.map((c) => Padding(
                              padding: const EdgeInsets.only(bottom: 2),
                              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                const Padding(padding: EdgeInsets.only(top: 5, right: 6), child: Icon(Icons.circle, size: 4, color: Colors.grey)),
                                Expanded(child: Text(c.trim(), style: const TextStyle(fontSize: 12, height: 1.3))),
                              ]),
                            )).toList()),
                        ),
                      ])),
                    ]),
                  );
                },
              )),
        ]),
      ),
    ));
  }

  String _workerName(String? id) {
    if (id == null) return '—';
    final w = _workers.firstWhere((w) => w['id'] == id, orElse: () => <String, dynamic>{});
    return (w['name'] as String?) ?? id;
  }

  String _bomCode(String? id) {
    if (id == null) return '—';
    final b = _boms.firstWhere((b) => b['id'] == id, orElse: () => <String, dynamic>{});
    return (b['code'] as String?) ?? id;
  }

  String _describeSaveChanges(Map<String, dynamic> old, List<_JobMat> mats, List<_JobOh> ohs, String dateStr, int prio) {
    final ch = <String>[];
    final oldQty = ((old['planned_qty'] as num?) ?? 0).toDouble();
    if (oldQty != _plannedQty) ch.add('Planned qty ${_trim(oldQty)} → ${_trim(_plannedQty)}');
    final oldPrio = (old['priority'] as num?)?.toInt() ?? 0;
    if (oldPrio != prio) ch.add('Priority $oldPrio → $prio');
    final oldWc = (old['work_center'] as String?)?.trim() ?? '';
    final newWc = _wcCtrl.text.trim();
    if (oldWc != newWc) ch.add('Work center ${oldWc.isEmpty ? '—' : oldWc} → ${newWc.isEmpty ? '—' : newWc}');
    final oldW = old['assigned_worker_id'] as String?;
    if (oldW != _assignedWorkerId) ch.add('Assigned to ${_workerName(oldW)} → ${_workerName(_assignedWorkerId)}');
    final oldCust = old['customer_id'] as String?;
    if (oldCust != _customerId) {
      if (_customerId == null) {
        ch.add('Customer cleared');
      } else if (oldCust == null) ch.add('Customer set to ${_custLabel[_customerId] ?? _customerId}');
      else ch.add('Customer ${_custLabel[oldCust] ?? oldCust} → ${_custLabel[_customerId] ?? _customerId}');
    }
    final oldBom = old['bom_id'] as String?;
    if (oldBom != _bomId) ch.add('BOM ${_bomCode(oldBom)} → ${_bomCode(_bomId)}');
    final oldDate = old['voucher_date'] as String?;
    if ((oldDate ?? '') != dateStr) ch.add('Date ${oldDate ?? '—'} → $dateStr');
    final oldNotes = (old['notes'] as String?)?.trim() ?? '';
    if (oldNotes != _notesCtrl.text.trim()) ch.add('Notes updated');
    final newMatSig = mats.map((l) => '${l.productId}:${_trim(l.qty)}').join(';');
    if (newMatSig != _origMatSig) ch.add('Materials updated');
    final newOhSig = ohs.map((l) => '${l.costType}|${l.descCtrl.text.trim()}|${_trim(l.amount)}').join(';');
    if (newOhSig != _origOhSig) ch.add('Labor & overhead updated');
    return ch.join(' · ');
  }

  Future<void> _delete() async {
    if (_current == null) return;
    if ((_runs.any((r) => r['status'] == 'posted'))) { _snack('This job has posted batches — void them before deleting'); return; }
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Delete job?'),
      content: const Text('This job card and its draft batches will be permanently deleted.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.pop(ctx, true), style: ElevatedButton.styleFrom(backgroundColor: Colors.red), child: const Text('Delete')),
      ],
    ));
    if (ok != true) return;
    try { await Supabase.instance.client.from('job_cards').delete().eq('id', _current!['id'] as String); _snack('Job deleted'); _newJob(); await _loadJobs(); }
    catch (e) { _snack(friendlyError('Delete failed', e)); }
  }

  Future<void> _toggleRunning() async {
    if (_current == null) return;
    final id = _current!['id'] as String;
    final next = !((_current!['is_running'] as bool?) ?? false);
    final firstStart = next && _current!['started_at'] == null;
    final nowIso = DateTime.now().toUtc().toIso8601String();
    setState(() => _busy = true);
    try {
      final Map<String, dynamic> upd = {'is_running': next, 'updated_at': nowIso};
      if (firstStart) upd['started_at'] = nowIso;
      await Supabase.instance.client.from('job_cards')
          .update(upd)
          .eq('id', id);
      if (mounted) {
        setState(() {
        _current!['is_running'] = next;
        if (firstStart) _current!['started_at'] = nowIso;
        final idx = _jobs.indexWhere((j) => j['id'] == id);
        if (idx >= 0) _jobs[idx]['is_running'] = next;
      });
      }
      await _logJobAudit(next ? 'started' : 'paused');
    } catch (e) { _snack(friendlyError('Could not update status', e)); }
    if (mounted) setState(() => _busy = false);
  }

  /// "On the Floor" — the manager's one-way start (no pause). A job stays on the
  /// floor through all its run days until it is completed or taken off. Mirrors
  /// exactly what a worker's QR scan does. [on] = put on floor / take off floor.
  Future<void> _toggleFloor(bool on) async {
    if (_current == null) return;
    final id = _current!['id'] as String;
    final nowIso = DateTime.now().toUtc().toIso8601String();
    setState(() => _busy = true);
    try {
      final Map<String, dynamic> upd = {'on_floor': on, 'updated_at': nowIso};
      if (on) {
        if (_current!['on_floor_at'] == null) upd['on_floor_at'] = nowIso;
        upd['floor_finished_at'] = null; // (re)starting clears a prior finish flag
        if (_status == 'queued') upd['status'] = 'in_progress';
      }
      await Supabase.instance.client.from('job_cards').update(upd).eq('id', id);
      if (mounted) {
        setState(() {
        _current!['on_floor'] = on;
        if (on && _current!['on_floor_at'] == null) _current!['on_floor_at'] = nowIso;
        if (on) { _current!['floor_finished_at'] = null; if (_status == 'queued') { _status = 'in_progress'; _current!['status'] = 'in_progress'; } }
        final idx = _jobs.indexWhere((j) => j['id'] == id);
        if (idx >= 0) { _jobs[idx]['on_floor'] = on; if (on) _jobs[idx]['status'] = _current!['status']; }
      });
      }
      await _logJobAudit(on ? 'floor_started' : 'floor_removed',
          notes: on ? 'Put on the floor' : 'Taken off the floor');
    } catch (e) { _snack(friendlyError('Could not update', e)); }
    if (mounted) setState(() => _busy = false);
  }

  /// Automation (SQL 324) creates jobs as 'draft'. Releasing makes it a normal
  /// queued job (visible on the floor / kiosk / QC).
  Future<void> _releaseDraft() async {
    if (_current == null || _status != 'draft') return;
    final id = _current!['id'] as String;
    setState(() => _busy = true);
    try {
      await Supabase.instance.client.from('job_cards')
          .update({'status': 'queued', 'updated_at': DateTime.now().toUtc().toIso8601String()})
          .eq('id', id).eq('status', 'draft');
      if (mounted) {
        setState(() {
        _status = 'queued';
        _current!['status'] = 'queued';
        final idx = _jobs.indexWhere((j) => j['id'] == id);
        if (idx >= 0) _jobs[idx]['status'] = 'queued';
      });
      }
      await _logJobAudit('released', notes: 'Draft released to production');
      _snack('Released — the job is now queued');
    } catch (e) { _snack(friendlyError('Could not release', e)); }
    if (mounted) setState(() => _busy = false);
  }

  String _esc(String s) => s
      .replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');

  String _buildJobCardHtml({bool withPrices = true}) {
    final jobNo = _current?['job_number'] as String? ?? 'New Job';
    final st = _status;
    final stLabel = st == 'completed' ? 'Completed' : st == 'cancelled' ? 'Voided' : st == 'in_progress' ? 'In progress' : st == 'draft' ? 'Draft' : 'Queued';
    final branch = (ref.read(selectedBranchProvider)?['name'] as String?) ?? '—';
    final dateStr = DateFormat('d MMM yyyy').format(_date);
    final bomFg = _bomLabel.isEmpty ? (_fgLabel.isEmpty ? '—' : _fgLabel) : (_fgLabel.isEmpty ? _bomLabel : '$_bomLabel — $_fgLabel');
    final wc = _wcCtrl.text.trim();
    final assignee = _assignedWorkerId != null ? ((_workers.firstWhere((w) => w['id'] == _assignedWorkerId, orElse: () => <String, dynamic>{})['name'] as String?) ?? '') : '';
    final prio = _priorityCtrl.text.trim();
    final comp = _componentsCost, oh = _laborOhCost, total = _totalCost, unit = _unitCost;
    final uid = ref.read(currentUserProvider)?.id;
    final by = uid != null ? ((_users.firstWhere((u) => u['id'] == uid, orElse: () => <String, dynamic>{})['name'] as String?) ?? '') : '';
    final printedAt = DateFormat(orgTime('d MMM yyyy, h:mm a')).format(DateTime.now());

    // Floor QR: a worker scans this to Start / Finish the job (no login). Only
    // shown for a saved job that has a token.
    String qrBlock = '';
    final token = _current?['floor_token'] as String?;
    if (token != null && token.isNotEmpty) {
      try {
        final origin = html.window.location.origin;
        final url = '$origin/#/f/$token';
        final svg = bc.Barcode.qrCode().toSvg(url, width: 108, height: 108, drawText: false);
        qrBlock = '<div class="qr">$svg<div class="qrc">Scan to Start / Finish</div></div>';
      } catch (_) { qrBlock = ''; }
    }

    // 1D barcode of the job number — scannable by any handheld barcode reader to
    // pull up the job. Shown for any saved job.
    String barBlock = '';
    if (_current != null && jobNo.isNotEmpty && jobNo != 'New Job') {
      try {
        final barSvg = bc.Barcode.code128().toSvg(jobNo, width: 200, height: 46, drawText: true, fontHeight: 12);
        barBlock = '<div class="bar">$barSvg</div>';
      } catch (_) { barBlock = ''; }
    }

    final mat = StringBuffer();
    for (var i = 0; i < _materials.length; i++) {
      final m = _materials[i];
      final lineCost = m.qty * (_prodCost[m.productId] ?? 0);
      mat.write('<tr><td class="n">${i + 1}</td><td>${_esc(m.productLabel)}</td><td class="r">${_trim(m.qty)}</td>'
          '<td>${_esc(_prodUom[m.productId] ?? '')}</td>'
          '${withPrices ? '<td class="r">${_money(lineCost)}</td>' : ''}</tr>');
    }
    final ohb = StringBuffer();
    for (final o in _overheads) {
      final desc = o.descCtrl.text.trim().isNotEmpty ? o.descCtrl.text.trim() : (o.costType == 'labor' ? 'Labor' : 'Overhead');
      ohb.write('<tr><td>${o.costType == 'labor' ? 'Labor' : 'Overhead'}</td><td>${_esc(desc)}</td><td class="r">${_money(o.amount)}</td></tr>');
    }
    final runb = StringBuffer();
    for (final r in _runs) {
      runb.write('<tr><td class="n">R${r['run_no']}</td><td>${_esc((r['run_date'] ?? '').toString())}</td>'
          '<td class="r">${_trim((r['produced_qty'] as num? ?? 0).toDouble())}</td>'
          '<td class="r">${_trim((r['accepted_qty'] as num? ?? 0).toDouble())}</td>'
          '<td class="r">${_trim((r['rejected_qty'] as num? ?? 0).toDouble())}</td>'
          '${withPrices ? '<td class="r">${_money((r['total_cost'] as num? ?? 0).toDouble())}</td>' : ''}'
          '<td>${_esc((r['status'] ?? '').toString())}</td></tr>');
    }

    final ohSection = (!withPrices || _overheads.isEmpty) ? '' :
      '<div class="sec">Labor &amp; overhead</div><table><thead><tr><th>Type</th><th>Description</th><th class="r">Amount</th></tr></thead>'
      '<tbody>${ohb.toString()}</tbody><tfoot><tr><td colspan="2">Total</td><td class="r">${_money(oh)}</td></tr></tfoot></table>';
    final runSection = _runs.isEmpty ? '' :
      '<div class="sec">Production batches</div><table><thead><tr><th class="n">Batch</th><th>Date</th><th class="r">Produced</th><th class="r">Accepted</th><th class="r">Rejected</th>${withPrices ? '<th class="r">Cost</th>' : ''}<th>Status</th></tr></thead>'
      '<tbody>${runb.toString()}</tbody></table>';
    final matCols = withPrices ? 4 : 3;
    final matBody = mat.toString().isEmpty ? '<tr><td colspan="$matCols" style="color:#999">No components.</td></tr>' : mat.toString();

    final specsBlock = bomSpecsHtml(_specBom, _specDocs);
    final notes = _notesCtrl.text.trim();
    final remarksBlock = notes.isEmpty ? '' :
      '<div class="sec">Remarks</div><div class="remarks">${_esc(notes)}</div>';
    final cardsBlock = !withPrices ? '' : '''<div class="cards">
  <div class="card"><div class="k">Components</div><div class="v">${_money(comp)}</div></div>
  <div class="card"><div class="k">Labor &amp; Overhead</div><div class="v">${_money(oh)}</div></div>
  <div class="card"><div class="k">Total absorbed</div><div class="v">${_money(total)}</div></div>
  <div class="card"><div class="k">Unit cost</div><div class="v">${NumberFormat('#,##0.0000').format(unit)}</div></div>
</div>''';
    final recipeTable = '<div class="sec">Recipe (per planned qty)</div>'
      '<table><thead><tr><th class="n">#</th><th>Component</th><th class="r">Qty</th><th>UOM</th>${withPrices ? '<th class="r">Cost</th>' : ''}</tr></thead>'
      '<tbody>$matBody</tbody>'
      '${withPrices ? '<tfoot><tr><td colspan="4">Components total</td><td class="r">${_money(comp)}</td></tr></tfoot>' : ''}</table>';

    return '''<!DOCTYPE html><html><head><meta charset="utf-8"><title>Job Card $jobNo${withPrices ? '' : ' (Internal)'}</title>
<style>@page{margin:0}
  @page { size: A4; margin:0; }
  * { box-sizing: border-box; }
  body { font-family: -apple-system, "Helvetica Neue", Arial, sans-serif; color: #1a1a1a; font-size: 12px; margin: 0; }
  .toolbar { padding: 10px 0; }
  .btn { background: #2f6fed; color: #fff; border: 0; padding: 8px 16px; border-radius: 6px; font-size: 13px; cursor: pointer; }
  h1 { font-size: 20px; margin: 0; }
  .sub { color: #666; font-size: 12px; margin-top: 2px; }
  .hdr { display: flex; justify-content: space-between; align-items: flex-start; border-bottom: 2px solid #222; padding-bottom: 10px; margin-bottom: 12px; }
  .meta { display: grid; grid-template-columns: 1fr 1fr 1fr; gap: 8px 24px; margin-bottom: 14px; }
  .meta .k { color: #888; font-size: 10px; text-transform: uppercase; letter-spacing: .3px; }
  .meta .v { font-size: 13px; font-weight: 600; }
  .cards { display: flex; gap: 10px; margin-bottom: 16px; }
  .card { flex: 1; border: 1px solid #e3e3e3; border-radius: 8px; padding: 8px 10px; }
  .card .k { color: #888; font-size: 10px; }
  .card .v { font-size: 16px; font-weight: 800; margin-top: 2px; }
  .remarks { font-size: 12px; white-space: pre-wrap; border: 1px solid #e3e3e3; border-radius: 8px; padding: 8px 10px; margin-bottom: 14px; }
  table { width: 100%; border-collapse: collapse; margin-bottom: 14px; }
  th { text-align: left; font-size: 10px; text-transform: uppercase; color: #888; border-bottom: 1px solid #ccc; padding: 6px 8px; }
  td { padding: 6px 8px; border-bottom: 1px solid #eee; font-size: 12px; }
  td.r, th.r { text-align: right; }
  td.n { color: #999; width: 40px; }
  tfoot td { font-weight: 800; border-top: 2px solid #222; border-bottom: 0; }
  .sec { font-size: 13px; font-weight: 700; margin: 4px 0 6px; }
  .foot { margin-top: 24px; padding-top: 8px; border-top: 1px solid #ddd; color: #888; font-size: 11px; display: flex; justify-content: space-between; }
  .qr { text-align: center; }
  .qr svg { width: 96px; height: 96px; display: block; }
  .qrc { font-size: 8.5px; color: #666; margin-top: 2px; letter-spacing: .2px; }
  .codes { display: flex; flex-direction: column; align-items: center; gap: 6px; }
  .bar { text-align: center; }
  .bar svg { width: 180px; height: 44px; display: block; }
  @media print { .no-print { display: none !important; } }
</style></head><body>
<div class="toolbar no-print"><button class="btn" onclick="window.print()">Print / Save as PDF</button></div>
<div class="hdr">
  <div><h1>Job Card</h1><div class="sub">$branch</div></div>
  <div style="display:flex;align-items:flex-start;gap:16px">
    <div style="text-align:right"><div style="font-size:16px;font-weight:800">${_esc(jobNo)}</div><div class="sub">$stLabel</div></div>
    <div class="codes">$qrBlock$barBlock</div>
  </div>
</div>
<div class="meta">
  <div><div class="k">Date</div><div class="v">$dateStr</div></div>
  <div><div class="k">BOM / Finished product</div><div class="v">${_esc(bomFg)}</div></div>
  <div><div class="k">Customer</div><div class="v">${_customerLabel.isEmpty ? '—' : _esc(_customerLabel)}</div></div>
  <div><div class="k">Work center</div><div class="v">${wc.isEmpty ? '—' : _esc(wc)}</div></div>
  <div><div class="k">Assigned to</div><div class="v">${assignee.isEmpty ? '—' : _esc(assignee)}</div></div>
  <div><div class="k">Priority</div><div class="v">${prio.isEmpty ? '0' : _esc(prio)}</div></div>
  <div><div class="k">Planned</div><div class="v">${_trim(_plannedQty)}</div></div>
  <div><div class="k">Produced</div><div class="v">${_trim(_producedQty)}</div></div>
  <div><div class="k">Remaining</div><div class="v">${_trim(_remainingQty)}</div></div>
</div>
$cardsBlock
$specsBlock
$remarksBlock
$recipeTable
$ohSection
$runSection
<div class="foot"><div>Printed by ${by.isEmpty ? '—' : _esc(by)}</div><div>$printedAt</div></div>
<script>window.onload=function(){setTimeout(function(){window.print();},250);};</script>
</body></html>''';
  }

  void _printJobCard({bool withPrices = true}) {
    if (_current == null) { _snack('Open a saved job card to print'); return; }
    // Only the PRICED copy is restricted to costing viewers. The shop-floor
    // (internal, no-price) copy is open to anyone on this screen — gating it
    // behind _canViewCost also locked out floor staff and Note & Print.
    if (withPrices && !_canViewCost) {
      _snack('You do not have permission to print the priced copy');
      return;
    }
    // Never emit a priced copy for a user who isn't allowed to see prices.
    final priced = withPrices && _canViewCost;
    try {
      final out = _buildJobCardHtml(withPrices: priced);
      final blob = html.Blob([out], 'text/html');
      final url = html.Url.createObjectUrlFromBlob(blob);
      html.window.open(url, '_blank');
      Future.delayed(const Duration(seconds: 60), () { try { html.Url.revokeObjectUrl(url); } catch (_) {} });
    } catch (e) { _snack(friendlyError('Print failed', e)); }
  }

  Future<void> _manageWorkCenters() async {
    final orgId = _orgId; if (orgId == null) return;
    final addCtrl = TextEditingController();
    await showDialog(context: context, builder: (ctx) => StatefulBuilder(builder: (ctx, setS) {
      Future<void> reload() async { await _loadWorkCenters(); setS(() {}); }
      return AlertDialog(
        title: const Text('Manage work centers'),
        content: SizedBox(width: 420, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: TextField(controller: addCtrl, decoration: const InputDecoration(hintText: 'New work center', isDense: true))),
            const SizedBox(width: 8),
            ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary),
              onPressed: () async {
                final name = addCtrl.text.trim(); if (name.isEmpty) return;
                try {
                  await Supabase.instance.client.from('work_centers').insert({
                    'id': 'wc_${DateTime.now().millisecondsSinceEpoch}', 'org_id': orgId, 'name': name, 'is_active': true,
                    'created_at': DateTime.now().toUtc().toIso8601String()});
                  addCtrl.clear(); await reload();
                } catch (e) { _snack(friendlyError('Add failed', e)); }
              }, child: const Text('Add')),
          ]),
          const SizedBox(height: 12),
          SizedBox(height: 300, width: 420, child: _workCenters.isEmpty
            ? const Center(child: Text('No work centers yet', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)))
            : ListView(children: _workCenters.map((w) => Row(children: [
                Expanded(child: Text(w['name'] as String? ?? '', style: const TextStyle(fontSize: 13))),
                Switch(value: w['is_active'] != false, onChanged: (v) async {
                  try { await Supabase.instance.client.from('work_centers').update({'is_active': v}).eq('id', w['id'] as String); await reload(); }
                  catch (e) { _snack(friendlyError('Update failed', e)); }
                }),
              ])).toList())),
        ])),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Done'))],
      );
    }));
    if (mounted) setState(() {});
  }

  Future<void> _manageWorkers() async {
    final orgId = _orgId; if (orgId == null) return;
    final addCtrl = TextEditingController();
    await showDialog(context: context, builder: (ctx) => StatefulBuilder(builder: (ctx, setS) {
      Future<void> reload() async { await _loadWorkers(); setS(() {}); }
      return AlertDialog(
        title: const Text('Manage workers'),
        content: SizedBox(width: 420, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: TextField(controller: addCtrl, decoration: const InputDecoration(hintText: 'New worker name', isDense: true))),
            const SizedBox(width: 8),
            ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary),
              onPressed: () async {
                final name = addCtrl.text.trim(); if (name.isEmpty) return;
                try {
                  await Supabase.instance.client.from('workers').insert({
                    'id': 'wkr_${DateTime.now().millisecondsSinceEpoch}', 'org_id': orgId, 'name': name, 'is_active': true,
                    'created_at': DateTime.now().toUtc().toIso8601String()});
                  addCtrl.clear(); await reload();
                } catch (e) { _snack(friendlyError('Add failed', e)); }
              }, child: const Text('Add')),
          ]),
          const SizedBox(height: 12),
          SizedBox(height: 300, width: 420, child: _workers.isEmpty
            ? const Center(child: Text('No workers yet', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)))
            : ListView(children: _workers.map((w) => Row(children: [
                Expanded(child: Text(w['name'] as String? ?? '', style: const TextStyle(fontSize: 13))),
                Switch(value: w['is_active'] != false, onChanged: (v) async {
                  try { await Supabase.instance.client.from('workers').update({'is_active': v}).eq('id', w['id'] as String); await reload(); }
                  catch (e) { _snack(friendlyError('Update failed', e)); }
                }),
              ])).toList())),
        ])),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Done'))],
      );
    }));
    if (mounted) setState(() {});
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(context: context, initialDate: _date, firstDate: DateTime(2020), lastDate: DateTime(2100));
    if (picked != null) setState(() => _date = picked);
  }

  // ---------- UI helpers ----------
  /// Field width. On a phone every field takes the full line — a 190px Branch
  /// beside a 140px Date left the "Bill of Materials" field with ~40px, which is
  /// what made its label wrap one letter per line.
  double _fw(double w) => context.isMobile ? double.infinity : w;

  /// Compact figure for the mobile batch card.
  Widget _runChip(String label, String value, Color color) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(label, style: const TextStyle(fontSize: 9, color: AppTheme.textSecondary)),
      Text(value, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: color)),
    ],
  );

  Widget _labeled(String label, Widget child) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Text(label, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: AppTheme.textSecondary)),
    const SizedBox(height: 5), child,
  ]);
  Widget _readonlyBox(String text) => Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
    decoration: BoxDecoration(color: const Color(0xFFF5F5F5), borderRadius: BorderRadius.circular(6), border: Border.all(color: AppTheme.border)),
    child: Text(text, style: const TextStyle(fontSize: 13), overflow: TextOverflow.ellipsis));
  Widget _dateField() => InkWell(onTap: _editable ? _pickDate : null, child: Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
    decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(6), border: Border.all(color: AppTheme.border)),
    child: Row(children: [const Icon(Icons.event, size: 15, color: AppTheme.textSecondary), const SizedBox(width: 8), Text(DateFormat('d MMM yyyy').format(_date), style: const TextStyle(fontSize: 13))])));

  // A status filter chip for the drawer (in addition to the search box).
  Widget _statusChip(String label, String value) {
    final sel = _statusFilter == value;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: GestureDetector(
        onTap: () => setState(() => _statusFilter = value),
        child: Container(
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: sel ? AppTheme.primary : Colors.white,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: sel ? AppTheme.primary : AppTheme.border),
          ),
          child: Text(label,
              style: TextStyle(
                  fontSize: 11,
                  fontWeight: sel ? FontWeight.w700 : FontWeight.w500,
                  color: sel ? Colors.white : AppTheme.textSecondary)),
        ),
      ),
    );
  }

  // Group the active job list by customer, each group led by a header with a
  // status roll-up (total / queued / in-progress). Jobs with no customer land
  // under "No customer" last.
  List<Widget> _groupedByCustomer(List<Map<String, dynamic>> jobs) {
    final groups = <String?, List<Map<String, dynamic>>>{};
    for (final j in jobs) {
      (groups[j['customer_id'] as String?] ??= []).add(j);
    }
    final keys = groups.keys.toList()
      ..sort((a, b) {
        if (a == null) return 1;
        if (b == null) return -1;
        return (_custLabel[a] ?? '')
            .toLowerCase()
            .compareTo((_custLabel[b] ?? '').toLowerCase());
      });
    final out = <Widget>[];
    for (final k in keys) {
      final list = groups[k]!;
      final queued =
          list.where((j) => (j['status'] as String? ?? 'queued') == 'queued').length;
      final inprog = list.where((j) => j['status'] == 'in_progress').length;
      final name = k == null
          ? 'No customer'
          : ((_custLabel[k] ?? '').isNotEmpty ? _custLabel[k]! : 'Customer');
      out.add(_custGroupHeader(name, list.length, queued, inprog));
      for (final j in list) {
        out.add(_jobTile(j));
      }
    }
    return out;
  }

  Widget _grpCount(String t, Color c) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(
            color: c.withOpacity(0.13), borderRadius: BorderRadius.circular(10)),
        child: Text(t,
            style: TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: c)),
      );

  Widget _custGroupHeader(String name, int total, int queued, int inprog) =>
      Container(
        color: const Color(0xFFF2F6FF),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(children: [
          const Icon(Icons.storefront_outlined, size: 13, color: AppTheme.primary),
          const SizedBox(width: 5),
          Expanded(
              child: Text(name,
                  style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      color: AppTheme.primary),
                  overflow: TextOverflow.ellipsis)),
          _grpCount('$total', AppTheme.textSecondary),
          if (queued > 0) ...[
            const SizedBox(width: 4),
            _grpCount('$queued queued', Colors.orange)
          ],
          if (inprog > 0) ...[
            const SizedBox(width: 4),
            _grpCount('$inprog running', Colors.blue)
          ],
        ]),
      );

  // One job row in the drawer list. Shared by the active list and the
  // collapsible Completed section.
  Widget _jobTile(Map<String, dynamic> j) {
    final sel = _current?['id'] == j['id'];
    final st = (j['status'] as String? ?? 'queued');
    final c = st == 'completed'
        ? Colors.green
        : st == 'cancelled'
            ? Colors.grey
            : st == 'in_progress'
                ? Colors.blue
                : st == 'draft'
                    ? Colors.blueGrey
                    : Colors.orange;
    final lbl = st == 'completed'
        ? 'Completed'
        : st == 'cancelled'
            ? 'Voided'
            : st == 'in_progress'
                ? 'In progress'
                : st == 'draft'
                    ? 'Draft (auto)'
                    : 'Queued';
    final planned = (j['planned_qty'] as num? ?? 0).toDouble();
    final produced = (j['produced_qty'] as num? ?? 0).toDouble();
    final jOpen = (j['is_open_ended'] as bool?) ?? false;
    final needsAttn = _jobUnacked(j);
    return InkWell(
      onTap: () => _loadJob(j, promptAck: true),
      child: Container(
        color: sel
            ? AppTheme.primary.withOpacity(0.07)
            : (needsAttn ? Colors.orange.withOpacity(0.09) : null),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            if (needsAttn)
              const Padding(
                  padding: EdgeInsets.only(right: 6),
                  child: _BlinkingDot(color: Colors.deepOrange, size: 9)),
            Expanded(
                child: Text(j['job_number'] as String? ?? '',
                    style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: sel ? AppTheme.primary : AppTheme.textPrimary))),
            if (needsAttn)
              const Padding(
                  padding: EdgeInsets.only(right: 6),
                  child: Text('NEW · unacked',
                      style: TextStyle(
                          fontSize: 8.5,
                          fontWeight: FontWeight.w800,
                          color: Colors.deepOrange))),
            if (j['is_running'] == true)
              const Padding(
                  padding: EdgeInsets.only(right: 6), child: RunningDot(size: 7)),
            Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                    color: c.withOpacity(0.13),
                    borderRadius: BorderRadius.circular(3)),
                child: Text(lbl,
                    style: TextStyle(
                        fontSize: 9, color: c, fontWeight: FontWeight.w700))),
          ]),
          const SizedBox(height: 2),
          Text(_prodLabel[j['product_id']] ?? '',
              style: TextStyle(
                  fontSize: 11,
                  color: sel ? AppTheme.primary : AppTheme.textSecondary),
              overflow: TextOverflow.ellipsis),
          Text(
              jOpen
                  ? '${_trim(produced)} made · open-ended'
                  : (j['closed_short'] == true)
                      ? '${_trim(produced)} / ${_trim(planned)} done  ·  closed short'
                      : '${_trim(produced)} / ${_trim(planned)} done  ·  ${_leftLabel(planned, produced)}',
              style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
          if (j['customer_id'] != null &&
              (_custLabel[j['customer_id']] ?? '').isNotEmpty)
            Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Row(children: [
                  const Icon(Icons.storefront_outlined,
                      size: 11, color: AppTheme.textSecondary),
                  const SizedBox(width: 3),
                  Expanded(
                      child: Text(_custLabel[j['customer_id']]!,
                          style: const TextStyle(
                              fontSize: 10, color: AppTheme.textSecondary),
                          overflow: TextOverflow.ellipsis)),
                ])),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Jobs are loaded org-wide but shown for the sidebar-selected branch only —
    // production moves stock at the job's branch, so the list must follow the
    // branch the user is looking at. Switching branch in the sidebar re-runs
    // build (we watch the provider) and re-filters here; we also refresh the
    // component on-hand figures for the new branch.
    final branchId = ref.watch(selectedBranchProvider)?['id'] as String?;
    ref.listen(selectedBranchProvider, (prev, next) {
      if ((prev?['id'] as String?) != (next?['id'] as String?)) _loadStock();
    });
    // "Open & note" from the app-global alert asks us to open a specific job.
    ref.listen(jobCardOpenRequestProvider, (prev, next) {
      if (next != null) _openRequestedJob(next);
    });
    final byBranch = branchId == null
        ? _jobs
        : _jobs.where((j) => j['branch_id'] == branchId).toList();

    // Customers that actually have jobs (in the current branch scope) — the only
    // options offered in the customer filter. Sorted by label.
    final custIds = <String>{
      for (final j in byBranch)
        if (j['customer_id'] != null && (j['customer_id'] as String).isNotEmpty)
          j['customer_id'] as String
    };
    final custOptions = custIds
        .map((id) => MapEntry(id, _custLabel[id] ?? id))
        .toList()
      ..sort((a, b) => a.value.toLowerCase().compareTo(b.value.toLowerCase()));
    _jobCustOptions = custOptions; // feed the searchable filter picker

    final searched = _listSearch.isEmpty ? byBranch : byBranch.where((j) {
      return matchesQuery('${j['job_number'] ?? ''} ${_prodLabel[j['product_id']] ?? ''}', _listSearch);
    }).toList();

    // Customer filter (in addition to search). Falls back to "all" if the chosen
    // customer no longer has jobs in scope (e.g. after a branch change).
    final custFiltered = (_custFilter == null || !custIds.contains(_custFilter))
        ? searched
        : searched.where((j) => j['customer_id'] == _custFilter).toList();

    // Status filter chips (in addition to search).
    String stOf(Map<String, dynamic> j) => (j['status'] as String? ?? 'queued');
    final filtered = _statusFilter == 'all'
        ? custFiltered
        : custFiltered.where((j) => stOf(j) == _statusFilter).toList();

    // Jobs awaiting acknowledgement bubble to the very top (and blink) until
    // someone notes them — regardless of the normal priority/serial order.
    // Stable partition keeps the existing order within each group.
    final surfaced = _ackFlowEnabled
        ? [
            ...filtered.where(_jobUnacked),
            ...filtered.where((j) => !_jobUnacked(j)),
          ]
        : filtered;

    // Split active (queued / in progress) from finished (completed / voided) so
    // finished jobs live in their own collapsible section of the drawer.
    bool isDone(Map<String, dynamic> j) =>
        stOf(j) == 'completed' || stOf(j) == 'cancelled';
    final activeJobs = surfaced.where((j) => !isDone(j)).toList();
    final doneJobs = surfaced.where(isDone).toList();

    final running = (_current?['is_running'] as bool?) ?? false;
    final onFloor = (_current?['on_floor'] as bool?) ?? false;
    final floorFinished = _current?['floor_finished_at'] != null;

    final wcNames = _workCenters.where((w) => w['is_active'] != false).map((w) => w['name'] as String).toList();
    { final cur = _wcCtrl.text.trim(); if (cur.isNotEmpty && !wcNames.contains(cur)) wcNames.add(cur); }
    final activeWorkers = _workers.where((w) => w['is_active'] != false).toList();
    if (_assignedWorkerId != null && !activeWorkers.any((w) => w['id'] == _assignedWorkerId)) {
      final cur = _workers.where((w) => w['id'] == _assignedWorkerId);
      if (cur.isNotEmpty) activeWorkers.add(cur.first);
    }

    // Desktop: list + detail side by side, unchanged.
    // Mobile:  the list fills the screen; picking a job pushes the detail as its
    //          own route with a back button. A 300px list beside a detail pane on
    //          a 380px phone left the detail unusable.
    final listPane = Container(
        decoration: const BoxDecoration(color: Colors.white, border: Border(right: BorderSide(color: AppTheme.border))),
        child: Column(children: [
          Container(padding: const EdgeInsets.fromLTRB(10, 10, 10, 8),
            decoration: const BoxDecoration(color: Colors.white, border: Border(bottom: BorderSide(color: AppTheme.border))),
            child: Column(children: [
              Row(children: [
                const Expanded(child: Text('Job Cards', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700))),
                ElevatedButton.icon(icon: const Icon(Icons.add, size: 13), label: const Text('New', style: TextStyle(fontSize: 11)),
                  style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4), minimumSize: Size.zero),
                  onPressed: _newJob),
              ]),
              const SizedBox(height: 8),
              TextField(decoration: const InputDecoration(hintText: 'Search...', prefixIcon: Icon(Icons.search, size: 15), isDense: true), onChanged: (v) => setState(() => _listSearch = v)),
              const SizedBox(height: 8),
              // Status filter chips, alongside the search.
              SizedBox(
                height: 26,
                child: ListView(scrollDirection: Axis.horizontal, children: [
                  _statusChip('All', 'all'),
                  if (_jobs.any((j) => j['status'] == 'draft')) _statusChip('Draft', 'draft'),
                  _statusChip('Queued', 'queued'),
                  _statusChip('In progress', 'in_progress'),
                  _statusChip('Completed', 'completed'),
                  _statusChip('Voided', 'cancelled'),
                ]),
              ),
              // Customer filter — searchable; lists only customers that have jobs.
              if (custOptions.isNotEmpty) ...[
                const SizedBox(height: 8),
                Row(children: [
                  const Icon(Icons.person_outline, size: 15, color: AppTheme.textSecondary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: _ProductField(
                      key: ValueKey('custfilter_${_custFilter ?? 'all'}'),
                      initialLabel: _custFilter != null ? (_custLabel[_custFilter] ?? '') : '',
                      filterFn: _filterJobCustomers,
                      onPick: (c) => setState(() => _custFilter = c['id'] as String?),
                    ),
                  ),
                  if (_custFilter != null)
                    IconButton(
                      icon: const Icon(Icons.clear, size: 15),
                      tooltip: 'Clear customer filter',
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints(),
                      padding: const EdgeInsets.only(left: 6),
                      onPressed: () => setState(() => _custFilter = null),
                    ),
                ]),
              ],
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.centerLeft,
                child: InkWell(
                  onTap: () => setState(() => _groupByCustomer = !_groupByCustomer),
                  borderRadius: BorderRadius.circular(4),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Icon(
                          _groupByCustomer
                              ? Icons.check_box
                              : Icons.check_box_outline_blank,
                          size: 15,
                          color: _groupByCustomer
                              ? AppTheme.primary
                              : AppTheme.textSecondary),
                      const SizedBox(width: 4),
                      Text('Group by customer',
                          style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: _groupByCustomer
                                  ? AppTheme.primary
                                  : AppTheme.textSecondary)),
                    ]),
                  ),
                ),
              ),
            ])),
          Expanded(child: _loadingList ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
            : filtered.isEmpty ? Center(child: BranchEmptyHint(_jobs.isEmpty ? 'No job cards yet' : 'No jobs match this filter', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)))
            : ListView(children: [
                // Active jobs (queued / in progress). When the filter itself is a
                // finished status, activeJobs is empty and only the section below shows.
                if (_groupByCustomer) ..._groupedByCustomer(activeJobs)
                else for (final j in activeJobs) _jobTile(j),
                // Completed / voided in their own collapsible section (only in the
                // "All" view — a specific finished-status filter lists them flat).
                if (doneJobs.isNotEmpty && _statusFilter == 'all') ...[
                  InkWell(
                    onTap: () => setState(() => _completedExpanded = !_completedExpanded),
                    child: Container(
                      color: const Color(0xFFF7F7F9),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                      child: Row(children: [
                        Icon(_completedExpanded ? Icons.expand_more : Icons.chevron_right,
                            size: 17, color: AppTheme.textSecondary),
                        const SizedBox(width: 4),
                        Text('Completed',
                            style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: AppTheme.textSecondary)),
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                          decoration: BoxDecoration(color: Colors.grey.shade300, borderRadius: BorderRadius.circular(10)),
                          child: Text('${doneJobs.length}', style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
                        ),
                      ]),
                    ),
                  ),
                  if (_completedExpanded) for (final j in doneJobs) _jobTile(j),
                ] else if (_statusFilter != 'all')
                  // A finished-status filter is active: list its jobs flat.
                  for (final j in doneJobs) _jobTile(j),
              ])),
        ]));

    final detailPane = Column(children: [
        // The action strip. On desktop everything fits one row. On a phone it did
        // not: "Produce Batch" — the primary action, and the one a floor
        // supervisor actually reaches for — was being clipped off the edge. So on
        // mobile the icons keep one row and the two real buttons get a full-width
        // row of their own beneath, as proper tap targets.
        LayoutBuilder(builder: (lCtx, lCons) {
        // Switch to the stacked layout on the actual PANE width, not just the
        // screen width. With the nav sidebar + job list open on a wide screen
        // the detail pane is narrow, and cramming the title + counts + every
        // action button into one Row squeezed the (Expanded) title to zero
        // width — which is what made "JOB-2026-0032" wrap one character per line
        // vertically. Below this width the two real buttons drop to their own
        // full-width row instead.
        final compact = context.isMobile || lCons.maxWidth < 860;
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: const BoxDecoration(color: Colors.white, border: Border(bottom: BorderSide(color: AppTheme.border))),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Row(children: [
              if (!context.isMobile) ...[
                IconButton(icon: Icon(_drawerOpen ? Icons.chevron_left : Icons.chevron_right, size: 18), onPressed: () => setState(() => _drawerOpen = !_drawerOpen), padding: EdgeInsets.zero, visualDensity: VisualDensity.compact),
                const SizedBox(width: 8),
                Expanded(child: Text(_current?['job_number'] as String? ?? 'New Job Card', maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700))),
              ],
              if (onFloor) const Padding(padding: EdgeInsets.only(right: 10), child: RunningDot(size: 9, withLabel: true)),
              if (!onFloor && floorFinished && _status != 'completed' && _status != 'cancelled')
                Padding(padding: const EdgeInsets.only(right: 10), child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(color: Colors.green.withOpacity(0.12), borderRadius: BorderRadius.circular(10)),
                  child: const Text('Finished — awaiting close', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: Color(0xFF16A34A))))),
              if (_current != null) Padding(padding: const EdgeInsets.only(right: 8), child: Text(_openEnded ? '${_trim(_producedQty)} made · open-ended' : (_current?['closed_short'] == true) ? '${_trim(_producedQty)} / ${_trim(_plannedQty)}  ·  closed short' : '${_trim(_producedQty)} / ${_trim(_plannedQty)}  ·  ${_leftLabel(_plannedQty, _producedQty)}',
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppTheme.primary))),
              if (context.isMobile) const Spacer(),
              if (_current != null) IconButton(icon: const Icon(Icons.fact_check_outlined, size: 20), onPressed: _showQcHistory, tooltip: 'QC History', visualDensity: VisualDensity.compact),
              if (_current != null && _isAdminTier) IconButton(icon: const Icon(Icons.history, size: 20), onPressed: _openAuditTrail, tooltip: 'Audit Trail', visualDensity: VisualDensity.compact),
              if (_current != null && _canViewCost) IconButton(icon: const Icon(Icons.print_outlined, size: 20), onPressed: () => _printJobCard(), tooltip: 'Print / PDF (with costs)', visualDensity: VisualDensity.compact),
              // Shop-floor copy carries no prices — available to everyone on this screen.
              if (_current != null) IconButton(icon: const Icon(Icons.engineering_outlined, size: 20), onPressed: () => _printJobCard(withPrices: false), tooltip: 'Shop-floor print (no prices)', visualDensity: VisualDensity.compact),
              if (_editable && _current != null) IconButton(icon: const Icon(Icons.delete_outline, color: Colors.red, size: 20), onPressed: _delete, tooltip: 'Delete', visualDensity: VisualDensity.compact),
              if (_current != null && _status == 'draft')
                Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: ElevatedButton.icon(
                    icon: _busy ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)) : const Icon(Icons.rocket_launch_outlined, size: 16),
                    label: const Text('Release to production', style: TextStyle(fontSize: 12)),
                    style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, foregroundColor: Colors.white, padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6), visualDensity: VisualDensity.compact),
                    onPressed: _busy ? null : _releaseDraft,
                  ),
                ),
              if (_current != null && _status != 'completed' && _status != 'cancelled' && _status != 'draft')
                Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: onFloor
                      ? OutlinedButton.icon(
                          icon: _busy ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.bolt, size: 16, color: AppTheme.primary),
                          label: const Text('Take off floor', style: TextStyle(fontSize: 12)),
                          style: OutlinedButton.styleFrom(foregroundColor: AppTheme.primary, side: const BorderSide(color: AppTheme.primary), padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6), visualDensity: VisualDensity.compact),
                          onPressed: _busy ? null : () => _toggleFloor(false))
                      : ElevatedButton.icon(
                          icon: _busy ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)) : const Icon(Icons.precision_manufacturing_outlined, size: 16),
                          label: const Text('Put on floor', style: TextStyle(fontSize: 12)),
                          style: ElevatedButton.styleFrom(backgroundColor: Colors.green.shade700, foregroundColor: Colors.white, padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6), visualDensity: VisualDensity.compact),
                          onPressed: _busy ? null : () => _toggleFloor(true)),
                ),
              // Wide pane keeps Save + Produce inline; a narrow pane drops them
              // to the full-width row below.
              if (!compact) ...[
                const SizedBox(width: 8),
                if (_editable) OutlinedButton.icon(
                  icon: _saving ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.save_outlined, size: 16),
                  label: const Text('Save'), onPressed: _saving || _busy ? null : () => _save()),
                const SizedBox(width: 8),
                if (_canProduce) ...[
                  OutlinedButton.icon(
                    icon: const Icon(Icons.flag_outlined, size: 16), label: Text(_openEnded ? 'Close job' : 'Finish short'),
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10)),
                    onPressed: _busy ? null : (_openEnded ? _closeOpenEnded : _finishShort)),
                  const SizedBox(width: 8),
                  ElevatedButton.icon(
                    icon: const Icon(Icons.add_task, size: 16), label: const Text('Produce Batch'),
                    style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10)),
                    onPressed: _busy ? null : _produceBatch),
                ],
              ],
            ]),
            // Narrow pane: the real buttons get their own full-width row.
            if (compact && (_editable || _canProduce)) ...[
              const SizedBox(height: 8),
              Row(children: [
                if (_editable)
                  Expanded(child: OutlinedButton.icon(
                    icon: _saving ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.save_outlined, size: 16),
                    label: const Text('Save'),
                    onPressed: _saving || _busy ? null : () => _save(),
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 12)),
                  )),
                if (_editable && _canProduce)
                  const SizedBox(width: 8),
                if (_canProduce) ...[
                  Expanded(child: OutlinedButton.icon(
                    icon: const Icon(Icons.flag_outlined, size: 16),
                    label: Text(_openEnded ? 'Close job' : 'Finish short'),
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 12)),
                    onPressed: _busy ? null : (_openEnded ? _closeOpenEnded : _finishShort),
                  )),
                  const SizedBox(width: 8),
                  Expanded(flex: 2, child: ElevatedButton.icon(
                    icon: const Icon(Icons.add_task, size: 16),
                    label: const Text('Produce Batch'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppTheme.primary,
                      padding: const EdgeInsets.symmetric(vertical: 12)),
                    onPressed: _busy ? null : _produceBatch,
                  )),
                ],
              ]),
            ],
          ])); }),
        Expanded(child: _loadingProducts
          ? const Center(child: CircularProgressIndicator())
          : SingleChildScrollView(padding: EdgeInsets.all(context.isMobile ? 12 : 20), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Wrap(spacing: 12, runSpacing: 14, crossAxisAlignment: WrapCrossAlignment.start, children: [
              SizedBox(width: _fw(190), child: _labeled('Branch', _readonlyBox((ref.watch(selectedBranchProvider)?['name'] as String?) ?? '—'))),
              SizedBox(width: _fw(140), child: _labeled('Date', _dateField())),
              SizedBox(width: _fw(480), child: _labeled('Bill of Materials *', _editable
                ? _ProductField(key: ValueKey('bom_${_current?['id'] ?? 'new'}_$_bomId'), initialLabel: _bomLabel.isEmpty ? '' : (_bomLabel + (_fgLabel.isNotEmpty ? ' — $_fgLabel' : '')), filterFn: _filterBoms, onPick: (b) => _pickBom(b['id'] as String))
                : _readonlyBox(_bomLabel.isEmpty ? '—' : '$_bomLabel — $_fgLabel'))),
            ]),
            const SizedBox(height: 14),
            Wrap(spacing: 12, runSpacing: 14, crossAxisAlignment: WrapCrossAlignment.start, children: [
              SizedBox(width: _fw(200), child: _labeled(_openEnded ? 'Planned Qty (open-ended)' : 'Planned Qty *', Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                TextField(controller: _plannedQtyCtrl, enabled: _editable && !_openEnded, keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
                  decoration: InputDecoration(isDense: true, hintText: _openEnded ? 'No fixed target' : null,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11)),
                  onChanged: (_) { if (_bomId != null && _current == null) _rescale(); setState(() {}); }),
                if (_editable) Padding(padding: const EdgeInsets.only(top: 2), child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Transform.scale(scale: 0.8, child: Switch(value: _openEnded, onChanged: (v) {
                    setState(() => _openEnded = v);
                    if (_bomId != null && _current == null) _rescale();
                  })),
                  const Flexible(child: Text('Open-ended (no target)', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary))),
                ])),
              ]))),
              SizedBox(width: _fw(100), child: _labeled('Priority', TextField(controller: _priorityCtrl, enabled: _editable, keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9]'))],
                decoration: const InputDecoration(isDense: true, hintText: '0', contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 11))))),
              SizedBox(width: _fw(210), child: _labeled('Work Center', Row(children: [
                Expanded(child: DropdownButtonFormField<String?>(
                  value: _wcCtrl.text.trim().isEmpty ? null : _wcCtrl.text.trim(), isExpanded: true,
                  decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 10)),
                  items: [const DropdownMenuItem<String?>(value: null, child: Text('—')),
                    ...wcNames.map((n) => DropdownMenuItem<String?>(value: n, child: Text(n, overflow: TextOverflow.ellipsis)))],
                  onChanged: _editable ? (v) => setState(() => _wcCtrl.text = v ?? '') : null)),
                if (_editable) IconButton(icon: const Icon(Icons.settings_outlined, size: 16), tooltip: 'Manage work centers',
                  visualDensity: VisualDensity.compact, padding: EdgeInsets.zero, constraints: const BoxConstraints(minWidth: 30), onPressed: _manageWorkCenters),
              ]))),
              SizedBox(width: _fw(230), child: _labeled('Assigned To', Row(children: [
                Expanded(child: DropdownButtonFormField<String?>(value: _assignedWorkerId, isExpanded: true,
                  decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 10)),
                  items: [const DropdownMenuItem<String?>(value: null, child: Text('—')),
                    ...activeWorkers.map((w) => DropdownMenuItem<String?>(value: w['id'] as String, child: Text(w['name'] as String? ?? '-', overflow: TextOverflow.ellipsis)))],
                  onChanged: _editable ? (v) => setState(() => _assignedWorkerId = v) : null)),
                if (_editable) IconButton(icon: const Icon(Icons.settings_outlined, size: 16), tooltip: 'Manage workers',
                  visualDensity: VisualDensity.compact, padding: EdgeInsets.zero, constraints: const BoxConstraints(minWidth: 30), onPressed: _manageWorkers),
              ]))),
            ]),
            const SizedBox(height: 14),
            Wrap(children: [
              SizedBox(width: _fw(420), child: _labeled('Customer (optional)', _editable
                ? Row(children: [
                    Expanded(child: _ProductField(
                      key: ValueKey('cust_${_current?['id'] ?? 'new'}_$_customerId'),
                      initialLabel: _customerLabel,
                      filterFn: _filterCustomers,
                      onPick: (c) => setState(() { _customerId = c['id'] as String?; _customerLabel = c['label'] as String? ?? ''; }))),
                    if (_customerId != null) IconButton(icon: const Icon(Icons.clear, size: 16), tooltip: 'Clear customer',
                      visualDensity: VisualDensity.compact, padding: EdgeInsets.zero, constraints: const BoxConstraints(minWidth: 30),
                      onPressed: () => setState(() { _customerId = null; _customerLabel = ''; })),
                  ])
                : _readonlyBox(_customerLabel.isEmpty ? '—' : _customerLabel))),
            ]),
            if (bomHasSpecs(_specBom, _specDocs)) ...[
              const SizedBox(height: 14),
              BomSpecsBox(bom: _specBom, docs: _specDocs, updated: _specsUpdated, onNoted: _noteSpecs),
            ],
            const SizedBox(height: 14),
            _labeled('Remarks (optional)', TextField(
              controller: _notesCtrl, enabled: _editable,
              minLines: 1, maxLines: 3,
              decoration: const InputDecoration(isDense: true,
                hintText: 'Note for the floor - special instructions, customer ask, etc.',
                contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 11)),
            )),
            const SizedBox(height: 18),
            if (_canViewCost && (_materials.isNotEmpty || _overheads.isNotEmpty)) ...[
              _costSummary(),
              const SizedBox(height: 14),
            ],
            _recipeSection(),
            const SizedBox(height: 18),
            _runsSection(),
          ]))),
      ]);

    return AdaptiveMasterDetail(
      selected: _current?['id'],
      detailTitle: _current?['job_number'] as String? ?? 'Job Card',
      list: listPane,
      detail: detailPane,
    );
  }

  Widget _costSummary() {
    final comp = _componentsCost;
    final oh = _laborOhCost;
    final total = comp + oh;
    final unit = _unitCost;
    Widget cell(String label, String value, Color color) => Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(label, style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
      const SizedBox(height: 2),
      Text(value, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: color)),
    ]));
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Cost (estimate — actual FIFO computed at batch posting)', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
        const SizedBox(height: 9),
        Row(children: [
          cell('Components', _money(comp), AppTheme.primary),
          cell('Labor & Overhead', _money(oh), Colors.green.shade700),
          cell('Total absorbed', _money(total), AppTheme.textPrimary),
          cell('Unit cost', NumberFormat('#,##0.0000').format(unit), Colors.deepPurple),
        ]),
      ]),
    );
  }

  Widget _recipeSection() {
    return Container(decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
      child: Column(children: [
        Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(color: AppTheme.background, borderRadius: const BorderRadius.vertical(top: Radius.circular(10))),
          child: Row(children: [
            Container(width: 6, height: 14, decoration: BoxDecoration(color: AppTheme.primary, borderRadius: BorderRadius.circular(2))),
            const SizedBox(width: 8),
            Text(_openEnded ? 'Recipe (per unit)' : 'Recipe (per planned qty)', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
            const SizedBox(width: 10),
            Expanded(child: Text(_openEnded ? 'Per finished unit. Each run consumes qty × units produced.' : 'From the BOM, scaled to Planned Qty. Each batch consumes its share.', style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary), overflow: TextOverflow.ellipsis)),
          ])),
        if (_materials.isEmpty) const Padding(padding: EdgeInsets.all(14), child: Text('Pick a BOM to load the recipe.', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
        if (_materials.isNotEmpty) Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6), decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border))),
          child: Row(children: [
            const SizedBox(width: 26, child: Text('#', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
            const Expanded(child: Text('Component', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
            const SizedBox(width: 12),
            const SizedBox(width: 80, child: Text('Qty required', textAlign: TextAlign.right, style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
            const SizedBox(width: 8),
            const SizedBox(width: 56, child: Text('UOM', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
            const SizedBox(width: 12),
            const SizedBox(width: 90, child: Text('In hand', textAlign: TextAlign.right, style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
            if (_canViewCost) const SizedBox(width: 110, child: Text('Cost', textAlign: TextAlign.right, style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
          ])),
        for (var i = 0; i < _materials.length; i++)
          Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7), decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border.withOpacity(0.4)))),
            child: Row(children: [
              SizedBox(width: 26, child: Text('${i + 1}', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary))),
              Expanded(child: Text(_materials[i].productLabel, style: const TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis)),
              const SizedBox(width: 12),
              SizedBox(width: 80, child: Text(_trim(_materials[i].qty), textAlign: TextAlign.right, style: const TextStyle(fontSize: 12))),
              const SizedBox(width: 8),
              SizedBox(width: 56, child: Text(_prodUom[_materials[i].productId] ?? '', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary), overflow: TextOverflow.ellipsis)),
              const SizedBox(width: 12),
              Builder(builder: (_) {
                final pid = _materials[i].productId;
                final onHand = pid == null ? null : (_prodStock[pid] ?? 0);
                final short = onHand != null && onHand < _materials[i].qty;
                return SizedBox(width: 90, child: Text(
                  onHand == null ? '—' : _trim(onHand),
                  textAlign: TextAlign.right,
                  style: TextStyle(fontSize: 12,
                    color: short ? AppTheme.danger : AppTheme.textPrimary,
                    fontWeight: short ? FontWeight.w700 : FontWeight.w400)));
              }),
              if (_canViewCost) SizedBox(width: 110, child: Text(_money(_materials[i].qty * (_prodCost[_materials[i].productId] ?? 0)), textAlign: TextAlign.right, style: const TextStyle(fontSize: 12))),
            ])),
        if (_canViewCost && _materials.isNotEmpty) Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border))),
          child: Row(children: [
            const Expanded(child: Text('Components total', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700))),
            Text(_money(_componentsCost), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppTheme.primary)),
          ])),
        if (_overheads.isNotEmpty) ...[
          Container(padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
            child: const Text('Labor & overhead (planned)', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.textSecondary))),
          for (var i = 0; i < _overheads.length; i++)
            Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border.withOpacity(0.4)))),
              child: Row(children: [
                SizedBox(width: 26, child: Icon(_overheads[i].costType == 'labor' ? Icons.engineering_outlined : Icons.bolt_outlined, size: 14, color: AppTheme.textSecondary)),
                Expanded(child: Text(
                  _overheads[i].descCtrl.text.trim().isNotEmpty ? _overheads[i].descCtrl.text.trim() : (_overheads[i].costType == 'labor' ? 'Labor' : 'Overhead'),
                  style: const TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis)),
                const SizedBox(width: 8),
                Container(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(color: AppTheme.background, borderRadius: BorderRadius.circular(3)),
                  child: Text(_overheads[i].costType == 'labor' ? 'Labor' : 'Overhead', style: const TextStyle(fontSize: 9, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
                if (_canViewCost) ...[
                  const SizedBox(width: 12),
                  SizedBox(width: 110, child: Text(_money(_overheads[i].amount), textAlign: TextAlign.right, style: const TextStyle(fontSize: 12))),
                ],
              ])),
          if (_canViewCost) Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            child: Row(children: [
              const Expanded(child: Text('Labor & overhead total (planned)', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700))),
              Text(_money(_overheads.fold<double>(0.0, (s, l) => s + l.amount)), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppTheme.primary)),
            ])),
        ],
      ]));
  }

  Widget _runsSection() {
    return Container(decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
      child: Column(children: [
        Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(color: AppTheme.background, borderRadius: const BorderRadius.vertical(top: Radius.circular(10))),
          child: Row(children: [
            Container(width: 6, height: 14, decoration: BoxDecoration(color: Colors.teal, borderRadius: BorderRadius.circular(2))),
            const SizedBox(width: 8),
            const Text('Production batches', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
            const Spacer(),
            Text('${_runs.where((r) => r['status'] == 'posted').length} posted', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
          ])),
        if (_runs.isEmpty) const Padding(padding: EdgeInsets.all(14), child: Text('No batches yet. Use "Produce Batch" to record production with QC.', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
        // Desktop: the table. Mobile: one card per batch — 424px of fixed columns
        // plus an Expanded date left "Date" as a one-letter-per-line column.
        if (_runs.isNotEmpty && !context.isMobile) Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6), decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border))),
          child: Row(children: [
            const SizedBox(width: 44, child: Text('Batch', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
            const Expanded(child: Text('Date', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
            const SizedBox(width: 70, child: Text('Produced', textAlign: TextAlign.right, style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
            const SizedBox(width: 70, child: Text('Accepted', textAlign: TextAlign.right, style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
            const SizedBox(width: 60, child: Text('Reject', textAlign: TextAlign.right, style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
            if (_canViewCost) const SizedBox(width: 100, child: Text('Cost', textAlign: TextAlign.right, style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
            const SizedBox(width: 116, child: Text('', style: TextStyle(fontSize: 11))),
          ])),
        if (!context.isMobile)
          for (final r in _runs)
            Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8), decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border.withOpacity(0.4)))),
              child: Row(children: [
                SizedBox(width: 44, child: Text('R${r['run_no']}', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700))),
                Expanded(child: Text('${r['run_date'] ?? ''}', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
                SizedBox(width: 70, child: Text(_trim((r['produced_qty'] as num? ?? 0).toDouble()), textAlign: TextAlign.right, style: const TextStyle(fontSize: 12))),
                SizedBox(width: 70, child: Text(_trim((r['accepted_qty'] as num? ?? 0).toDouble()), textAlign: TextAlign.right, style: const TextStyle(fontSize: 12, color: Colors.green))),
                SizedBox(width: 60, child: Text(_trim((r['rejected_qty'] as num? ?? 0).toDouble()), textAlign: TextAlign.right, style: const TextStyle(fontSize: 12, color: Colors.red))),
                if (_canViewCost) SizedBox(width: 100, child: Text(_money((r['total_cost'] as num? ?? 0).toDouble()), textAlign: TextAlign.right, style: const TextStyle(fontSize: 12))),
                SizedBox(width: 116, child: Align(alignment: Alignment.centerRight, child: r['status'] == 'posted'
                  ? Row(mainAxisSize: MainAxisSize.min, children: [
                      IconButton(onPressed: () => _printRunLabels(r), icon: const Icon(Icons.label_outline, size: 18),
                          tooltip: 'Print labels', visualDensity: VisualDensity.compact),
                      TextButton(onPressed: _busy ? null : () => _voidRun(r), style: TextButton.styleFrom(foregroundColor: Colors.red, padding: const EdgeInsets.symmetric(horizontal: 6), minimumSize: Size.zero), child: const Text('Void', style: TextStyle(fontSize: 12))),
                    ])
                  : Text(r['status'] as String? ?? '', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)))),
              ])),
        if (context.isMobile)
          for (final r in _runs)
            Container(
              margin: const EdgeInsets.fromLTRB(10, 6, 10, 0),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: AppTheme.background,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: AppTheme.border),
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Text('R${r['run_no']}', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800)),
                  const SizedBox(width: 8),
                  Expanded(child: Text('${r['run_date'] ?? ''}', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary))),
                  if (_canViewCost) Text(_money((r['total_cost'] as num? ?? 0).toDouble()), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800)),
                ]),
                const SizedBox(height: 6),
                Row(children: [
                  _runChip('Produced', _trim((r['produced_qty'] as num? ?? 0).toDouble()), AppTheme.textPrimary),
                  const SizedBox(width: 8),
                  _runChip('Accepted', _trim((r['accepted_qty'] as num? ?? 0).toDouble()), Colors.green.shade700),
                  const SizedBox(width: 8),
                  _runChip('Reject', _trim((r['rejected_qty'] as num? ?? 0).toDouble()), Colors.red.shade700),
                  const Spacer(),
                  if (r['status'] == 'posted')
                    IconButton(onPressed: () => _printRunLabels(r), icon: const Icon(Icons.label_outline, size: 18),
                        tooltip: 'Print labels', visualDensity: VisualDensity.compact),
                  if (r['status'] == 'posted')
                    TextButton(onPressed: _busy ? null : () => _voidRun(r),
                      style: TextButton.styleFrom(foregroundColor: Colors.red, padding: const EdgeInsets.symmetric(horizontal: 6), minimumSize: Size.zero),
                      child: const Text('Void', style: TextStyle(fontSize: 12)))
                  else
                    Text(r['status'] as String? ?? '', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                ]),
              ]),
            ),
        if (context.isMobile) const SizedBox(height: 10),
      ]));
  }
}

class _ProductField extends StatefulWidget {
  final String initialLabel;
  final List<Map<String, dynamic>> Function(String) filterFn;
  final void Function(Map<String, dynamic>) onPick;
  const _ProductField({super.key, required this.initialLabel, required this.filterFn, required this.onPick});
  @override State<_ProductField> createState() => _ProductFieldState();
}

class _ProductFieldState extends State<_ProductField> {
  final _ctrl = TextEditingController();
  final _focus = FocusNode();
  bool _open = false; String _q = ''; bool _picked = false;

  @override void initState() {
    super.initState();
    _ctrl.text = widget.initialLabel;
    _picked = widget.initialLabel.isNotEmpty;
    _focus.addListener(() { if (!_focus.hasFocus) Future.delayed(const Duration(milliseconds: 160), () { if (mounted && !_focus.hasFocus) setState(() => _open = false); }); });
  }
  @override void dispose() { _ctrl.dispose(); _focus.dispose(); super.dispose(); }

  @override Widget build(BuildContext context) {
    final res = widget.filterFn(_q);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      TextField(controller: _ctrl, focusNode: _focus,
        decoration: InputDecoration(hintText: 'Search...', isDense: true, contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
          border: OutlineInputBorder(borderSide: BorderSide(color: _picked ? Colors.green : const Color(0xFFE0E0E0))),
          enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: _picked ? Colors.green : const Color(0xFFE0E0E0))),
          suffixIcon: _picked ? const Icon(Icons.check_circle, size: 14, color: Colors.green) : null),
        style: const TextStyle(fontSize: 12),
        onChanged: (v) => setState(() { _q = v; _open = true; _picked = false; }),
        onTap: () => setState(() { _q = _picked ? '' : _ctrl.text; _open = true; })),
      if (_open && res.isNotEmpty) Container(constraints: const BoxConstraints(maxHeight: 220), margin: const EdgeInsets.only(top: 2),
        decoration: BoxDecoration(color: Colors.white, border: Border.all(color: AppTheme.border), borderRadius: BorderRadius.circular(6),
          boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.08), blurRadius: 8)]),
        child: ListView(shrinkWrap: true, children: res.map((p) => InkWell(
          onTap: () { widget.onPick(p); _ctrl.text = p['label'] as String? ?? ''; setState(() { _open = false; _picked = true; _q = ''; }); _focus.unfocus(); },
          child: Padding(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7), child: Text(p['label'] as String? ?? '', style: const TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis)),
        )).toList())),
    ]);
  }
}

/// A softly pulsing dot used to flag a job that still needs acknowledgement.
class _BlinkingDot extends StatefulWidget {
  final Color color;
  final double size;
  const _BlinkingDot({required this.color, this.size = 9});
  @override
  State<_BlinkingDot> createState() => _BlinkingDotState();
}

class _BlinkingDotState extends State<_BlinkingDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 650))
    ..repeat(reverse: true);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: Tween<double>(begin: 1.0, end: 0.15).animate(_c),
      child: Container(
        width: widget.size,
        height: widget.size,
        decoration: BoxDecoration(
          color: widget.color,
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(
                color: widget.color.withOpacity(0.6),
                blurRadius: 5,
                spreadRadius: 1),
          ],
        ),
      ),
    );
  }
}
