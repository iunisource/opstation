import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/layout/main_layout.dart' show selectedBranchProvider, stockCountPendingProvider;
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';
import '../../auth/auth_controller.dart';

/// Stock > Stock counts.
///
/// Two people use this screen:
///  * a Storekeeper counts (blind: no book stock, no earlier counts), recounts, and finishes;
///  * an approver or admin reviews the tally, accepts or rejects each difference with a reason,
///    posts the count, and (admin) can void a posted count.
/// Every rule is enforced by the server functions (SQL 499 / 500); this screen only calls them.
class ErpStockCountsScreen extends ConsumerStatefulWidget {
  const ErpStockCountsScreen({super.key});
  @override
  ConsumerState<ErpStockCountsScreen> createState() => _ErpStockCountsScreenState();
}

const _kReasons = ['Damaged', 'Missing', 'Found extra', 'Wrong entry earlier', 'Pack size mix-up', 'Other'];
final _qtyFmt = NumberFormat('#,##0.##');
final _moneyFmt = NumberFormat('#,##0');

String _qty(num? v) => v == null ? '' : _qtyFmt.format(v);

class _ErpStockCountsScreenState extends ConsumerState<ErpStockCountsScreen> {
  bool _loading = true;
  bool _keeper = false, _reviewer = false, _admin = false, _live = false;
  String? _error;

  String? get _org => ref.read(currentUserProvider)?.orgId;

  @override
  void initState() {
    super.initState();
    _role();
  }

  Future<void> _role() async {
    final org = _org;
    if (org == null) return;
    try {
      final r = await Supabase.instance.client.rpc('count_my_role', params: {'p_org': org});
      final m = Map<String, dynamic>.from(r as Map);
      if (!mounted) return;
      setState(() {
        _keeper = m['storekeeper'] == true;
        _reviewer = m['reviewer'] == true;
        _admin = m['admin'] == true;
        _live = m['live'] == true;
        _loading = false;
      });
    } catch (e) {
      if (mounted) setState(() { _loading = false; _error = friendlyError('Could not open stock counts', e); });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) return Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(_error!)));
    if (_keeper) return Column(children: [if (!_live) const _PracticeBanner(), Expanded(child: _KeeperView(orgId: _org!))]);
    if (_reviewer) return Column(children: [if (!_live) const _PracticeBanner(), Expanded(child: _ReviewerView(orgId: _org!, isAdmin: _admin))]);
    return const Center(child: Padding(
      padding: EdgeInsets.all(24),
      child: Text('Stock counts are for Storekeepers and approvers. Ask an admin to give you access.'),
    ));
  }
}

class _PracticeBanner extends StatelessWidget {
  const _PracticeBanner();
  @override
  Widget build(BuildContext context) => Container(
        width: double.infinity,
        color: const Color(0xFFFEF3C7),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: const Text('PRACTICE MODE — counts work normally, but posting never changes stock. An admin switches on "Stock counts are LIVE" in Settings when ready.',
            style: TextStyle(color: Color(0xFF92400E), fontWeight: FontWeight.w700, fontSize: 13)),
      );
}

// ─────────────────────────────────────────────────────────────────────────────
// Storekeeper: count, recount, finish. Blind: only product names and what the user typed.
// ─────────────────────────────────────────────────────────────────────────────
class _KeeperView extends ConsumerStatefulWidget {
  final String orgId;
  const _KeeperView({required this.orgId});
  @override
  ConsumerState<_KeeperView> createState() => _KeeperViewState();
}

class _KeeperViewState extends ConsumerState<_KeeperView> {
  final _c = Supabase.instance.client;
  bool _loading = true, _busy = false;
  List<Map<String, dynamic>> _tasks = [];
  final Map<String, TextEditingController> _qtyCtl = {};
  final Map<String, TextEditingController> _scanCtl = {};
  final Map<String, FocusNode> _scanFocus = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final c in _qtyCtl.values) { c.dispose(); }
    for (final c in _scanCtl.values) { c.dispose(); }
    for (final f in _scanFocus.values) { f.dispose(); }
    super.dispose();
  }

  void _snack(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  Future<void> _load() async {
    try {
      final r = await _c.rpc('my_count_tasks', params: {'p_org': widget.orgId});
      if (!mounted) return;
      setState(() {
        _tasks = (r as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
        _loading = false;
      });
    } catch (e) {
      if (mounted) setState(() => _loading = false);
      _snack(friendlyError('Could not load your counts', e));
    }
  }

  // One group per count and round.
  Map<String, List<Map<String, dynamic>>> get _groups {
    final g = <String, List<Map<String, dynamic>>>{};
    for (final t in _tasks) { g.putIfAbsent('${t['count_id']}|${t['round']}', () => []).add(t); }
    return g;
  }

  String _newId() => '${DateTime.now().microsecondsSinceEpoch}_${_qtyCtl.length}';

  Future<void> _submit(String countId, int round, List<Map<String, dynamic>> scans) async {
    setState(() => _busy = true);
    try {
      final r = await _c.rpc('submit_count_scans', params: {'p_count': countId, 'p_round': round, 'p_scans': scans});
      final m = Map<String, dynamic>.from(r as Map);
      final refused = (m['refused'] as List?) ?? const [];
      if (refused.isNotEmpty) {
        _snack('${(refused.first as Map)['message']}');
      } else {
        _snack('Saved');
      }
      await _load();
    } catch (e) {
      _snack(friendlyError('Could not save', e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveQty(Map<String, dynamic> t) async {
    final key = '${t['count_id']}|${t['round']}|${t['product_id']}';
    final ctl = _qtyCtl[key];
    final q = double.tryParse((ctl?.text ?? '').trim());
    if (q == null) { _snack('Type how many you counted. Type 0 if there is none.'); return; }
    await _submit('${t['count_id']}', (t['round'] as num).toInt(), [
      {'client_uuid': _newId(), 'product_id': t['product_id'], 'qty': q, 'scanned_at': DateTime.now().toUtc().toIso8601String(), 'device': 'web'},
    ]);
    ctl?.clear();
  }

  Future<void> _scan(String countId, int round, String code) async {
    final c = code.trim();
    if (c.isEmpty) return;
    await _submit(countId, round, [
      {'client_uuid': _newId(), 'barcode': c, 'qty': 1, 'scanned_at': DateTime.now().toUtc().toIso8601String(), 'device': 'web'},
    ]);
    final k = '$countId|$round';
    _scanCtl[k]?.clear();
    _scanFocus[k]?.requestFocus();
  }

  Future<void> _finish(String countId, int round) async {
    setState(() => _busy = true);
    try {
      if (round == 1) {
        try {
          await _c.rpc('close_counting', params: {'p_count': countId, 'p_drop_uncounted': false});
        } catch (e) {
          final msg = e.toString();
          if (!msg.contains('not counted yet')) rethrow;
          final leave = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('Some items are not counted'),
              content: const Text('Leave the uncounted items out of this count and finish?'),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep counting')),
                ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Leave them out')),
              ],
            ),
          );
          if (leave != true) return;
          await _c.rpc('close_counting', params: {'p_count': countId, 'p_drop_uncounted': true});
        }
        try { await _c.rpc('submit_count_round', params: {'p_count': countId, 'p_round': 1}); } catch (_) {}
        _snack('Counting finished. Differences will be recounted by someone else.');
      } else {
        await _c.rpc('submit_recount', params: {'p_count': countId, 'p_round': round});
        try { await _c.rpc('submit_count_round', params: {'p_count': countId, 'p_round': round}); } catch (_) {}
        _snack('Recount sent.');
      }
      await _load();
    } catch (e) {
      _snack(friendlyError('Could not finish', e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _startQuick() async {
    final branch = ref.read(selectedBranchProvider)?['id'] as String?;
    if (branch == null) { _snack('Choose your branch at the top first.'); return; }
    setState(() => _busy = true);
    try {
      await _c.rpc('create_quick_count', params: {'p_org': widget.orgId, 'p_branch': branch});
      await _load();
    } catch (e) {
      _snack(friendlyError('Could not start the count', e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static const _kind = {'quick': 'Quick count', 'full': 'Full count', 'spot': 'Spot check'};
  static const _roundName = {1: 'Count', 2: 'Recount', 3: 'Supervisor count'};

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    final groups = _groups;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: ListView(children: [
        Row(children: [
          const Expanded(child: Text('Stock counts', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800))),
          OutlinedButton.icon(onPressed: _busy ? null : _load, icon: const Icon(Icons.refresh, size: 16), label: const Text('Refresh')),
          if (groups.isEmpty) ...[
            const SizedBox(width: 8),
            ElevatedButton.icon(onPressed: _busy ? null : _startQuick, icon: const Icon(Icons.playlist_add_check, size: 18), label: const Text("Start today's quick count")),
          ],
        ]),
        const SizedBox(height: 4),
        const Text('Count what is on the shelf. You will not see the book quantity.', style: TextStyle(color: AppTheme.textSecondary)),
        const SizedBox(height: 12),
        if (groups.isEmpty)
          const Padding(padding: EdgeInsets.all(32), child: Center(child: Text('Nothing to count right now.', style: TextStyle(color: AppTheme.textSecondary)))),
        for (final e in groups.entries) _group(e.key, e.value),
      ]),
    );
  }

  Widget _group(String key, List<Map<String, dynamic>> rows) {
    final first = rows.first;
    final countId = '${first['count_id']}';
    final round = (first['round'] as num).toInt();
    final sk = '$countId|$round';
    final scanCtl = _scanCtl.putIfAbsent(sk, () => TextEditingController());
    final focus = _scanFocus.putIfAbsent(sk, () => FocusNode());
    final done = rows.where((r) => r['counted'] == true).length;
    return Card(
      margin: const EdgeInsets.only(bottom: 16),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: Text('${first['count_no']}  ·  ${_kind['${first['kind']}'] ?? ''}  ·  ${_roundName[round]}',
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800))),
            Text('$done of ${rows.length} counted', style: const TextStyle(color: AppTheme.textSecondary)),
          ]),
          const SizedBox(height: 10),
          Row(children: [
            Expanded(
              child: TextField(
                controller: scanCtl,
                focusNode: focus,
                enabled: !_busy,
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.qr_code_scanner, size: 18),
                  labelText: 'Scan a barcode (adds 1 piece, or a full pack for a pack barcode)',
                  isDense: true, border: OutlineInputBorder(),
                ),
                onSubmitted: (v) => _scan(countId, round, v),
              ),
            ),
          ]),
          const SizedBox(height: 10),
          for (final t in rows) _row(t),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: ElevatedButton.icon(
              onPressed: _busy ? null : () => _finish(countId, round),
              icon: const Icon(Icons.check, size: 18),
              label: Text(round == 1 ? 'Finish counting' : 'Finish recount'),
            ),
          ),
        ]),
      ),
    );
  }

  Widget _row(Map<String, dynamic> t) {
    final key = '${t['count_id']}|${t['round']}|${t['product_id']}';
    final ctl = _qtyCtl.putIfAbsent(key, () => TextEditingController());
    final counted = t['counted'] == true;
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 6),
      decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: Color(0xFFE5E7EB)))),
      child: Row(children: [
        SizedBox(width: 24, child: counted ? const Icon(Icons.check_circle, size: 18, color: Color(0xFF16A34A)) : const SizedBox()),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('${t['name'] ?? ''}', style: const TextStyle(fontWeight: FontWeight.w600)),
          if ((t['zone'] ?? '').toString().isNotEmpty || (t['barcode'] ?? '').toString().isNotEmpty)
            Text([if ((t['zone'] ?? '').toString().isNotEmpty) 'Zone ${t['zone']}', if ((t['barcode'] ?? '').toString().isNotEmpty) '${t['barcode']}'].join('  ·  '),
                style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
        ])),
        SizedBox(
          width: 120,
          child: TextField(
            controller: ctl,
            enabled: !_busy,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
            decoration: InputDecoration(labelText: counted ? 'Add more' : 'Pieces', isDense: true, border: const OutlineInputBorder()),
            onSubmitted: (_) => _saveQty(t),
          ),
        ),
        const SizedBox(width: 8),
        OutlinedButton(onPressed: _busy ? null : () => _saveQty(t), child: const Text('Save')),
      ]),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Approver / admin: the tally, decisions, posting.
// ─────────────────────────────────────────────────────────────────────────────
class _ReviewerView extends ConsumerStatefulWidget {
  final String orgId;
  final bool isAdmin;
  const _ReviewerView({required this.orgId, required this.isAdmin});
  @override
  ConsumerState<_ReviewerView> createState() => _ReviewerViewState();
}

class _ReviewerViewState extends ConsumerState<_ReviewerView> {
  final _c = Supabase.instance.client;
  bool _loading = true, _busy = false;
  List<Map<String, dynamic>> _counts = [];
  Map<String, String> _branchNames = {};
  Set<String> _virtualBranchIds = {}; // processors / off-site places: never counted
  Map<String, dynamic>? _open;
  bool _loadingLines = false;
  // product id -> round -> line
  Map<String, Map<int, Map<String, dynamic>>> _byProduct = {};
  Map<String, Map<String, dynamic>> _products = {};
  Map<String, String> _userNames = {};
  // count id -> round -> names of the people who counted it (needs SQL 513)
  Map<String, Map<int, List<String>>> _people = {};
  // Counter accuracy (needs SQL 514) and, for a count waiting for a recount, who could still recount it.
  List<Map<String, dynamic>> _acc = [];
  Map<String, dynamic>? _blockers;
  String _filter = 'all';
  final _searchCtl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _loadCounts();
  }

  @override
  void dispose() {
    _searchCtl.dispose();
    super.dispose();
  }

  void _snack(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  Future<void> _loadCounts() async {
    setState(() => _loading = true);
    try {
      final rows = await _c.from('stock_counts').select().eq('org_id', widget.orgId).order('created_at', ascending: false).limit(200);
      final br = await _c.from('branches').select('id, name, is_virtual').eq('org_id', widget.orgId);
      final ppl = <String, Map<int, List<String>>>{};
      try {
        final pr = await _c.rpc('count_people', params: {'p_org': widget.orgId});
        for (final r in pr as List) {
          final n = '${r['user_name'] ?? ''}'.trim();
          if (n.isEmpty) continue;
          final list = ppl.putIfAbsent('${r['count_id']}', () => {}).putIfAbsent((r['round'] as num).toInt(), () => []);
          if (!list.contains(n)) list.add(n);
        }
      } catch (_) {} // older database: the names simply do not show
      var acc = <Map<String, dynamic>>[];
      try {
        final ar = await _c.rpc('count_accuracy_people', params: {'p_org': widget.orgId});
        acc = (ar as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      } catch (_) {} // older database: no score card
      if (!mounted) return;
      ref.invalidate(stockCountPendingProvider); // the menu badge follows what this list shows
      setState(() {
        _acc = acc;
        _people = ppl;
        _counts = (rows as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
        _branchNames = {for (final b in br as List) '${b['id']}': '${b['name']}'};
        _virtualBranchIds = {for (final b in br) if (b['is_virtual'] == true) '${b['id']}'};
        _loading = false;
      });
    } catch (e) {
      if (mounted) setState(() => _loading = false);
      _snack(friendlyError('Could not load counts', e));
    }
  }

  Future<void> _openCount(Map<String, dynamic> c) async {
    setState(() { _open = c; _loadingLines = true; _byProduct = {}; _filter = 'all'; _searchCtl.clear(); _blockers = null; });
    try {
      if ('${c['status']}' == 'recount') {
        try {
          final b = await _c.rpc('count_recount_blockers', params: {'p_count': c['id']});
          _blockers = Map<String, dynamic>.from(b as Map);
        } catch (_) {}
      }
      final lines = <Map<String, dynamic>>[];
      var from = 0;
      while (true) {
        final page = await _c.from('stock_count_lines').select().eq('count_id', c['id']).order('product_id').range(from, from + 999);
        lines.addAll((page as List).map((e) => Map<String, dynamic>.from(e as Map)));
        if (page.length < 1000) break;
        from += 1000;
      }
      final pids = lines.map((l) => '${l['product_id']}').toSet().toList();
      final prods = <String, Map<String, dynamic>>{};
      for (var i = 0; i < pids.length; i += 150) {
        final r = await _c.from('products').select('id, name, barcode').inFilter('id', pids.sublist(i, (i + 150).clamp(0, pids.length)));
        for (final p in r as List) { prods['${p['id']}'] = Map<String, dynamic>.from(p as Map); }
      }
      final uids = <String>{for (final l in lines) ...[if (l['counted_by'] != null) '${l['counted_by']}', if (l['decided_by'] != null) '${l['decided_by']}']}.toList();
      final names = <String, String>{};
      if (uids.isNotEmpty) {
        final r = await _c.from('users').select('id, name').inFilter('id', uids);
        for (final u in r as List) { names['${u['id']}'] = '${u['name']}'; }
      }
      final bp = <String, Map<int, Map<String, dynamic>>>{};
      for (final l in lines) { bp.putIfAbsent('${l['product_id']}', () => {})[(l['round'] as num).toInt()] = l; }
      if (!mounted) return;
      setState(() { _byProduct = bp; _products = prods; _userNames = names; _loadingLines = false; });
    } catch (e) {
      if (mounted) setState(() => _loadingLines = false);
      _snack(friendlyError('Could not load the count', e));
    }
  }

  Future<void> _refreshOpen() async {
    final id = _open?['id'];
    if (id == null) return;
    final r = await _c.from('stock_counts').select().eq('id', id).single();
    _open = Map<String, dynamic>.from(r as Map);
    await _openCount(_open!);
    await _loadCounts();
  }

  Future<void> _newQuick() async {
    final branch = ref.read(selectedBranchProvider)?['id'] as String?;
    if (branch == null) { _snack('Choose a branch at the top first.'); return; }
    setState(() => _busy = true);
    try {
      await _c.rpc('create_quick_count', params: {'p_org': widget.orgId, 'p_branch': branch});
      await _loadCounts();
      _snack('Quick count created. Storekeepers will see it in their list.');
    } catch (e) {
      _snack(friendlyError('Could not create the count', e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _newFull() async {
    final branch = ref.read(selectedBranchProvider)?['id'] as String?;
    if (branch == null) { _snack('Choose a branch at the top first.'); return; }
    final zoneCtl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Full count'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Every item with stock at this branch will be counted. Sales and transfers can carry on while people count.'),
          const SizedBox(height: 12),
          TextField(controller: zoneCtl, decoration: const InputDecoration(labelText: 'Zone (optional)', hintText: 'e.g. Godown 2', isDense: true, border: OutlineInputBorder())),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Start')),
        ],
      ),
    );
    final zone = zoneCtl.text.trim();
    zoneCtl.dispose();
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      await _c.rpc('create_full_count', params: {'p_org': widget.orgId, 'p_branch': branch, 'p_product_ids': null, 'p_zone': zone.isEmpty ? null : zone});
      await _loadCounts();
    } catch (e) {
      _snack(friendlyError('Could not create the count', e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // The item's latest round that has a count in it.
  Map<String, dynamic>? _latest(Map<int, Map<String, dynamic>> r) {
    for (final n in [3, 2, 1]) {
      final l = r[n];
      if (l != null && l['counted_qty'] != null) return l;
    }
    return r[1];
  }

  String _statusOf(Map<int, Map<String, dynamic>> r) {
    final lat = _latest(r)!;
    final d = lat['decision'];
    if (d == 'no_change') return 'ok';
    if (d == 'accepted') return 'accepted';
    if (d == 'rejected') return 'rejected';
    if (r[3] != null && r[3]!['counted_qty'] == null) return 'wait3';
    if (r[2] != null && r[2]!['counted_qty'] == null) return 'wait2';
    return 'decide';
  }

  Future<void> _decide(String productId, String decision) async {
    String? reason, note;
    final noteCtl = TextEditingController();
    String? pick;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setD) => AlertDialog(
        title: Text(decision == 'accepted' ? 'Accept this difference' : 'Reject this difference'),
        content: SizedBox(
          width: 380,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${_products[productId]?['name'] ?? ''}', style: const TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 10),
            if (decision == 'accepted')
              DropdownButtonFormField<String>(
                value: pick,
                decoration: const InputDecoration(labelText: 'Reason', isDense: true, border: OutlineInputBorder()),
                items: [for (final r in _kReasons) DropdownMenuItem(value: r, child: Text(r))],
                onChanged: (v) => setD(() => pick = v),
              ),
            const SizedBox(height: 10),
            TextField(
              controller: noteCtl,
              maxLines: 2,
              decoration: InputDecoration(
                labelText: decision == 'accepted' ? 'Note (needed for "Other")' : 'Why are you rejecting it?',
                isDense: true, border: const OutlineInputBorder()),
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: Text(decision == 'accepted' ? 'Accept' : 'Reject')),
        ],
      )),
    );
    reason = pick;
    note = noteCtl.text.trim();
    noteCtl.dispose();
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      await _c.rpc('decide_line', params: {
        'p_count': _open!['id'], 'p_product': productId, 'p_decision': decision,
        'p_reason': reason, 'p_note': note.isEmpty ? null : note,
      });
      await _openCount(_open!);
    } catch (e) {
      _snack(friendlyError('Could not save the decision', e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _post() async {
    var n = 0;
    double net = 0;
    for (final r in _byProduct.values) {
      final l = _latest(r);
      if (l != null && l['decision'] == 'accepted') {
        n++;
        net += (l['diff_value'] as num?)?.toDouble() ?? 0;
      }
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_open!['is_practice'] == true ? 'Finish this practice count?' : 'Post this count?'),
        content: Text(n == 0
            ? 'No stock will change. The count will be closed.'
            : (_open!['is_practice'] == true
                ? 'PRACTICE: $n item(s) would change stock (net Rs. ${_moneyFmt.format(net)}). Nothing will be posted.'
                : '$n item(s) will change stock, net value Rs. ${_moneyFmt.format(net)}. This is posted as one stock adjustment.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Post')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      final r = await _c.rpc('post_count', params: {'p_count': _open!['id']});
      _snack('$r');
      await _refreshOpen();
    } catch (e) {
      _snack(friendlyError('Could not post the count', e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clearPractice() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Clear practice counts?'),
        content: const Text('All practice counts and what was typed into them are deleted. Real counts are not touched. Stock is not affected.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Clear')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      final n = await _c.rpc('clear_practice_counts', params: {'p_org': widget.orgId});
      _snack('Cleared $n practice count(s).');
      await _loadCounts();
    } catch (e) {
      _snack(friendlyError('Could not clear practice counts', e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _void() async {
    final ctl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Void this count?'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('The stock adjustment is reversed. Nothing is deleted.'),
          const SizedBox(height: 10),
          TextField(controller: ctl, decoration: const InputDecoration(labelText: 'Reason', isDense: true, border: OutlineInputBorder())),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Void')),
        ],
      ),
    );
    final reason = ctl.text.trim();
    ctl.dispose();
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      await _c.rpc('void_count', params: {'p_count': _open!['id'], 'p_reason': reason});
      _snack('Count voided.');
      await _refreshOpen();
    } catch (e) {
      _snack(friendlyError('Could not void the count', e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static const _kind = {'quick': 'Quick', 'full': 'Full', 'spot': 'Spot'};
  /// "Count: Ali  ·  Recount: Bilal  ·  Supervisor: Sana" for one count.
  String _whoLine(String countId) {
    final m = _people[countId];
    if (m == null || m.isEmpty) return '';
    const names = {1: 'Count', 2: 'Recount', 3: 'Supervisor'};
    return [for (final r in [1, 2, 3]) if (m[r] != null && m[r]!.isNotEmpty) '${names[r]}: ${m[r]!.join(', ')}'].join('  ·  ');
  }

  Widget _onceTag() => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(color: const Color(0xFFFEF3C7), borderRadius: BorderRadius.circular(12)),
        child: const Text('Counted once', style: TextStyle(color: Color(0xFF92400E), fontWeight: FontWeight.w700, fontSize: 12)),
      );

  static const _statusLabel = {
    'counting': 'Counting', 'recount': 'Recounting', 'review': 'To approve', 'posted': 'Posted', 'voided': 'Voided',
  };

  /// A count cancelled before posting is stored as 'voided' with cancelled_at filled in.
  String _statusText(Map<String, dynamic> c, String st) =>
      (st == 'voided' && c['cancelled_at'] != null) ? 'Cancelled' : (_statusLabel[st] ?? st);

  Future<void> _cancelCount() async {
    final ctl = TextEditingController();
    String? err;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setD) => AlertDialog(
        title: const Text('Cancel this count?'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Storekeepers will no longer see it. Stock is not changed. The reason is kept on the count.'),
          const SizedBox(height: 10),
          TextField(
            controller: ctl,
            autofocus: true,
            onChanged: (_) { if (err != null) setD(() => err = null); },
            decoration: InputDecoration(labelText: 'Reason (required)', isDense: true, border: const OutlineInputBorder(), errorText: err),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep count')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF991B1B), foregroundColor: Colors.white),
            onPressed: () {
              if (ctl.text.trim().isEmpty) { setD(() => err = 'Enter a reason first'); return; }
              Navigator.pop(ctx, true);
            },
            child: const Text('Cancel count'),
          ),
        ],
      )),
    );
    final reason = ctl.text.trim();
    ctl.dispose();
    if (ok != true || reason.isEmpty) return;
    setState(() => _busy = true);
    try {
      await _c.rpc('cancel_count', params: {'p_count': '${_open!['id']}', 'p_reason': reason});
      _snack('Count cancelled.');
      await _refreshOpen();
    } catch (e) {
      _snack(friendlyError('Could not cancel the count', e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Color _statusColor(String s) {
    switch (s) {
      case 'review': return const Color(0xFFB45309);
      case 'posted': return const Color(0xFF166534);
      case 'voided': return const Color(0xFF991B1B);
      default: return const Color(0xFF475569);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_open != null) return _detail();
    if (_loading) return const Center(child: CircularProgressIndicator());
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Expanded(child: Text('Stock counts', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800))),
          OutlinedButton.icon(onPressed: _busy ? null : _loadCounts, icon: const Icon(Icons.refresh, size: 16), label: const Text('Refresh')),
          if (widget.isAdmin) ...[
            const SizedBox(width: 4),
            IconButton(tooltip: 'Count settings', onPressed: _scoreSettings, icon: const Icon(Icons.settings_outlined)),
          ],
          if (widget.isAdmin && _counts.any((c) => c['is_practice'] == true)) ...[
            const SizedBox(width: 8),
            OutlinedButton.icon(onPressed: _busy ? null : _clearPractice, icon: const Icon(Icons.cleaning_services_outlined, size: 16), label: const Text('Clear practice counts')),
          ],
          const SizedBox(width: 8),
          OutlinedButton.icon(onPressed: _busy ? null : _newFull, icon: const Icon(Icons.inventory_2_outlined, size: 16), label: const Text('Full count')),
          const SizedBox(width: 8),
          ElevatedButton.icon(onPressed: _busy ? null : _newQuick, icon: const Icon(Icons.playlist_add_check, size: 18), label: const Text('New quick count')),
        ]),
        const SizedBox(height: 4),
        const Text('Counts wait for a recount, then for your decision. Stock changes only when you post.', style: TextStyle(color: AppTheme.textSecondary)),
        const SizedBox(height: 12),
        Expanded(
          child: _counts.isEmpty
              ? const Center(child: Text('No counts yet. Start a quick count.', style: TextStyle(color: AppTheme.textSecondary)))
              : ListView.separated(
                  itemCount: _counts.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (_, i) {
                    final c = _counts[i];
                    final st = '${c['status']}';
                    final at = DateTime.tryParse('${c['created_at']}')?.toLocal();
                    return ListTile(
                      onTap: () => _openCount(c),
                      title: Text('${c['is_practice'] == true ? 'PRACTICE  ·  ' : ''}${c['count_no']}  ·  ${_kind['${c['kind']}'] ?? ''}  ·  ${_branchNames['${c['branch_id']}'] ?? ''}', style: const TextStyle(fontWeight: FontWeight.w700)),
                      subtitle: Text([
                        if (at != null) DateFormat('d MMM yyyy, h:mm a').format(at),
                        if (_whoLine('${c['id']}').isNotEmpty) _whoLine('${c['id']}'),
                      ].join('\n')),
                      isThreeLine: _whoLine('${c['id']}').isNotEmpty,
                      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                        if (st == 'recount') ...[_onceTag(), const SizedBox(width: 6)],
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(color: _statusColor(st).withOpacity(0.12), borderRadius: BorderRadius.circular(12)),
                          child: Text(_statusText(c, st), style: TextStyle(color: _statusColor(st), fontWeight: FontWeight.w700, fontSize: 12)),
                        ),
                      ]),
                    );
                  },
                ),
        ),
      ]),
    );
  }

  // ── count settings (gear) ────────────────────────────────────────────────
  Future<void> _scoreSettings() async {
    const keys = ['org.count_score_on', 'org.count_score_close_qty', 'org.count_score_close_pct', 'org.count_score_close_credit', 'org.count_score_last',
      'org.count_auto_on', 'org.count_auto_time', 'org.count_auto_branches'];
    final vals = <String, String>{};
    try {
      final r = await _c.from('app_config').select('key, value').eq('org_id', widget.orgId).inFilter('key', keys);
      for (final e in r as List) { vals['${e['key']}'] = '${e['value']}'; }
    } catch (_) {}
    var on = (vals['org.count_score_on'] ?? 'true') != 'false';
    final qty = TextEditingController(text: vals['org.count_score_close_qty'] ?? '2');
    final pct = TextEditingController(text: vals['org.count_score_close_pct'] ?? '2');
    final credit = TextEditingController(text: vals['org.count_score_close_credit'] ?? '50');
    final last = TextEditingController(text: vals['org.count_score_last'] ?? '10');
    var autoOn = (vals['org.count_auto_on'] ?? 'false') == 'true';
    final autoTime = TextEditingController(text: vals['org.count_auto_time'] ?? '11:00');
    final autoBranches = <String>{
      ...(vals['org.count_auto_branches'] ?? '').split(',').map((e) => e.trim()).where((e) => e.isNotEmpty),
    };
    InputDecoration dec(String l, String suffix) => InputDecoration(labelText: l, suffixText: suffix, isDense: true, border: const OutlineInputBorder());
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setD) => AlertDialog(
        title: const Text('Count settings'),
        content: SizedBox(
          width: 460,
          child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            SwitchListTile(contentPadding: EdgeInsets.zero, value: on, onChanged: (v) => setD(() => on = v), title: const Text('Show the score to counters')),
            const Text('Each item is compared with the final figure (the recount, or the book when nothing was recounted). '
                'Same number = exact. Within the limits below = close. Anything else = off.',
                style: TextStyle(color: AppTheme.textSecondary, fontSize: 12.5)),
            const SizedBox(height: 12),
            Row(children: [
              Expanded(child: TextField(controller: qty, keyboardType: TextInputType.number, decoration: dec('Close if off by up to', 'pieces'))),
              const SizedBox(width: 10),
              Expanded(child: TextField(controller: pct, keyboardType: TextInputType.number, decoration: dec('or up to', '% of item'))),
            ]),
            const SizedBox(height: 10),
            Row(children: [
              Expanded(child: TextField(controller: credit, keyboardType: TextInputType.number, decoration: dec('Credit for a close item', '%'))),
              const SizedBox(width: 10),
              Expanded(child: TextField(controller: last, keyboardType: TextInputType.number, decoration: dec('Average of last', 'counts'))),
            ]),
            const SizedBox(height: 8),
            const Text('Score = (exact + close × credit) ÷ items counted. Only posted counts are scored.', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
            const Divider(height: 28),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: autoOn,
              onChanged: (v) => setD(() => autoOn = v),
              title: const Text('Auto daily stock count'),
              subtitle: const Text('Each day a quick count is created by itself and every storekeeper is told (push and ringer).'),
            ),
            if (autoOn) ...[
              const SizedBox(height: 8),
              SizedBox(
                width: 200,
                child: TextField(controller: autoTime, decoration: dec('Create it at (Karachi time)', 'HH:mm')),
              ),
              const SizedBox(height: 12),
              const Text('Branches', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
              const SizedBox(height: 2),
              const Text('Pick none to count every branch.', style: TextStyle(color: AppTheme.textSecondary, fontSize: 12)),
              const SizedBox(height: 6),
              Wrap(spacing: 8, runSpacing: 6, children: [
                for (final e in _branchNames.entries)
                  if (!_virtualBranchIds.contains(e.key))
                  FilterChip(
                    label: Text(e.value),
                    selected: autoBranches.contains(e.key),
                    onSelected: (v) => setD(() { if (v) { autoBranches.add(e.key); } else { autoBranches.remove(e.key); } }),
                  ),
              ]),
              const SizedBox(height: 8),
              const Text('A branch is skipped if it already has a count open, or already had its automatic count today.',
                  style: TextStyle(color: AppTheme.textSecondary, fontSize: 12)),
            ],
          ])),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
        ],
      )),
    );
    final out = {
      'org.count_score_on': on ? 'true' : 'false',
      'org.count_score_close_qty': '${(double.tryParse(qty.text.trim()) ?? 2).clamp(0, 1000)}',
      'org.count_score_close_pct': '${(double.tryParse(pct.text.trim()) ?? 2).clamp(0, 100)}',
      'org.count_score_close_credit': '${(double.tryParse(credit.text.trim()) ?? 50).clamp(0, 100).round()}',
      'org.count_score_last': '${(int.tryParse(last.text.trim()) ?? 10).clamp(1, 100)}',
      'org.count_auto_on': autoOn ? 'true' : 'false',
      'org.count_auto_time': () {
        final m = RegExp(r'^\s*([01]?\d|2[0-3]):([0-5]\d)\s*$').firstMatch(autoTime.text);
        return m == null ? '11:00' : '${m.group(1)!.padLeft(2, '0')}:${m.group(2)}';
      }(),
      'org.count_auto_branches': autoBranches.join(','),
    };
    qty.dispose(); pct.dispose(); credit.dispose(); last.dispose(); autoTime.dispose();
    if (ok != true) return;
    try {
      for (final e in out.entries) {
        final v = e.value.endsWith('.0') ? e.value.substring(0, e.value.length - 2) : e.value;
        await _c.from('app_config').upsert({'key': e.key, 'value': v, 'org_id': widget.orgId}, onConflict: 'key,org_id,branch_id');
      }
      _snack('Count settings saved.');
      await _loadCounts();
    } catch (e) {
      _snack(friendlyError('Could not save the settings', e));
    }
  }

  // ── when nobody else can recount ─────────────────────────────────────────
  Future<void> _enterRecount() async {
    final pending = <String>[
      for (final e in _byProduct.entries) if (e.value[2] != null && e.value[2]!['counted_qty'] == null) e.key,
    ]..sort((a, b) => '${_products[a]?['name'] ?? ''}'.compareTo('${_products[b]?['name'] ?? ''}'));
    if (pending.isEmpty) return;
    final ctl = {for (final p in pending) p: TextEditingController()};
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Enter the recount'),
        content: SizedBox(
          width: 460,
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Count these items yourself and type what you found. It is recorded under your name. Leave an item empty to do it later.',
                  style: TextStyle(color: AppTheme.textSecondary)),
              const SizedBox(height: 10),
              for (final p in pending)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(children: [
                    Expanded(child: Text('${_products[p]?['name'] ?? p}', style: const TextStyle(fontWeight: FontWeight.w600))),
                    SizedBox(width: 110, child: TextField(controller: ctl[p], keyboardType: TextInputType.number, decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), hintText: 'Counted'))),
                  ]),
                ),
            ]),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save recount')),
        ],
      ),
    );
    final entered = {for (final p in pending) p: double.tryParse(ctl[p]!.text.trim())};
    for (final t in ctl.values) { t.dispose(); }
    if (ok != true) return;
    setState(() => _busy = true);
    var done = 0;
    String? err;
    for (final e in entered.entries) {
      if (e.value == null) continue;
      try {
        await _c.rpc('admin_recount_line', params: {'p_count': _open!['id'], 'p_product': e.key, 'p_qty': e.value});
        done++;
      } catch (x) {
        err = friendlyError('Could not save the recount', x);
        break;
      }
    }
    if (err != null) { _snack(err); } else if (done > 0) { _snack('$done item(s) recounted.');}
    if (mounted) setState(() => _busy = false);
    await _refreshOpen();
  }

  Future<void> _skipRecount() async {
    final ctl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Skip the recount?'),
        content: SizedBox(
          width: 400,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('The count goes straight to approval on the first count and is marked "Not recounted".'),
            const SizedBox(height: 10),
            TextField(controller: ctl, maxLines: 2, decoration: const InputDecoration(labelText: 'Why is it skipped?', isDense: true, border: OutlineInputBorder())),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Skip recount')),
        ],
      ),
    );
    final reason = ctl.text.trim();
    ctl.dispose();
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      await _c.rpc('skip_recount', params: {'p_count': _open!['id'], 'p_reason': reason});
      await _refreshOpen();
    } catch (e) {
      _snack(friendlyError('Could not skip the recount', e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ── detail page ──────────────────────────────────────────────────────────
  Widget _chip(String text, Color bg, Color fg) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(999)),
        child: Text(text, style: TextStyle(color: fg, fontWeight: FontWeight.w700, fontSize: 12)),
      );

  Widget _card({required Widget child, Color? color, Color? border}) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: color ?? Colors.white,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: border ?? const Color(0xFFE2E8F0)),
        ),
        child: child,
      );

  Widget _stepper(String status, bool skipped, bool blocked) {
    final cur = const {'counting': 0, 'recount': 1, 'review': 2, 'posted': 3}[status] ?? -1;
    final steps = [
      ('Counting', 'Storekeeper'),
      ('Recount', skipped ? 'Skipped' : (blocked ? 'Blocked: no second counter' : 'A different person')),
      ('Approve', 'You decide each difference'),
      ('Posted', _open?['is_practice'] == true ? 'Practice: stock will not change' : 'Stock changes'),
    ];
    return _card(
      child: Wrap(spacing: 24, runSpacing: 10, children: [
        for (var i = 0; i < steps.length; i++)
          SizedBox(
            width: 210,
            child: Row(children: [
              Container(
                width: 28, height: 28, alignment: Alignment.center,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: (i == 1 && blocked && cur == 1) ? const Color(0xFFDC2626) : (i < cur || cur == 3 ? const Color(0xFF16A34A) : (i == cur ? AppTheme.primary : const Color(0xFFE2E8F0))),
                ),
                child: i < cur || cur == 3
                    ? const Icon(Icons.check, size: 16, color: Colors.white)
                    : Text('${i + 1}', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: i == cur ? Colors.white : const Color(0xFF475569))),
              ),
              const SizedBox(width: 10),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(steps[i].$1, style: TextStyle(fontWeight: FontWeight.w700, color: i > cur && cur >= 0 ? AppTheme.textSecondary : null)),
                Text(steps[i].$2, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
              ])),
            ]),
          ),
      ]),
    );
  }

  Widget _blockedBanner() {
    Widget option(String title, String text, Widget action, {bool strong = false}) => Expanded(
          child: Container(
            constraints: const BoxConstraints(minWidth: 240),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: strong ? AppTheme.primary : const Color(0xFFFCD34D), width: strong ? 2 : 1),
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: const TextStyle(fontWeight: FontWeight.w800)),
              const SizedBox(height: 4),
              Text(text, style: const TextStyle(fontSize: 13, color: Color(0xFF475569))),
              const SizedBox(height: 10),
              action,
            ]),
          ),
        );
    final names = _whoLine('${_open!['id']}');
    return _card(
      color: const Color(0xFFFFFBEB),
      border: const Color(0xFFFCD34D),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Icon(Icons.warning_amber_rounded, color: Color(0xFFB45309)),
          const SizedBox(width: 10),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Nobody can recount this yet', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 16, color: Color(0xFF92400E))),
            const SizedBox(height: 2),
            Text('The recount must be done by a different person than the first count. ${names.isEmpty ? '' : '($names) '}'
                'There is no other Storekeeper to do it. Choose how to move this count forward:',
                style: const TextStyle(color: Color(0xFF78350F))),
          ])),
        ]),
        const SizedBox(height: 12),
        IntrinsicHeight(
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            option('A. Add another Storekeeper', 'Best for the long run. The recount then shows on their phone. Add one in Users with the Storekeeper role.',
                const SizedBox.shrink()),
            const SizedBox(width: 12),
            option('B. Recount it yourself', 'Enter the recount figures here. They are recorded under your name.',
                ElevatedButton(onPressed: _busy ? null : _enterRecount, child: const Text('Enter recount here')), strong: true),
            const SizedBox(width: 12),
            option('C. Skip the recount', 'Go straight to approval on the first count. A reason is required and the count is marked "Not recounted".',
                OutlinedButton(onPressed: _busy ? null : _skipRecount, child: const Text('Skip with a reason'))),
          ]),
        ),
      ]),
    );
  }

  Widget _stat(String label, String value, String note, {Color? color}) => Expanded(
        child: _card(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(label.toUpperCase(), style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: AppTheme.textSecondary, letterSpacing: 0.4)),
            const SizedBox(height: 4),
            Text(value, style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800, color: color)),
            Text(note, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
          ]),
        ),
      );

  Widget _accuracyCard() {
    final rows = _acc.where((r) => r['score_pct'] != null).take(3).toList();
    return Expanded(
      child: _card(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('COUNTER ACCURACY', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: AppTheme.textSecondary, letterSpacing: 0.4)),
          const SizedBox(height: 6),
          if (rows.isEmpty)
            const Text('Scores appear after a count is posted.', style: TextStyle(color: AppTheme.textSecondary, fontSize: 13))
          else
            for (final r in rows)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(children: [
                  Expanded(flex: 3, child: Text('${r['user_name']}'.isEmpty ? 'Unknown' : '${r['user_name']}', overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600))),
                  Expanded(flex: 3, child: ClipRRect(borderRadius: BorderRadius.circular(4), child: LinearProgressIndicator(value: ((r['score_pct'] as num).toDouble() / 100).clamp(0.0, 1.0).toDouble(), minHeight: 6, backgroundColor: const Color(0xFFE2E8F0), color: const Color(0xFF16A34A)))),
                  const SizedBox(width: 8),
                  Text('${(r['score_pct'] as num).round()}%', style: const TextStyle(fontWeight: FontWeight.w800, color: Color(0xFF15803D))),
                ]),
              ),
        ]),
      ),
    );
  }

  Widget _detail() {
    final c = _open!;
    final status = '${c['status']}';
    final skipped = c['recount_skipped_at'] != null;
    final pendingRecount = [for (final r in _byProduct.values) if (r[2] != null && r[2]!['counted_qty'] == null) 1].length;
    final blocked = status == 'recount' && pendingRecount > 0 && ((_blockers?['others'] as num?)?.toInt() ?? 1) == 0;
    int rank(String p) {
      final st = _statusOf(_byProduct[p]!);
      return st == 'decide' ? 0 : (st == 'wait2' || st == 'wait3') ? 1 : 2;
    }
    bool isAttention(String p) { final st = _statusOf(_byProduct[p]!); return st == 'decide' || st == 'wait2' || st == 'wait3'; }
    bool isMatch(String p) => _statusOf(_byProduct[p]!) == 'ok';
    bool isDecided(String p) { final st = _statusOf(_byProduct[p]!); return st == 'accepted' || st == 'rejected'; }
    final all = _byProduct.keys.toList()
      ..sort((a, b) {
        final r = rank(a).compareTo(rank(b));
        return r != 0 ? r : '${_products[a]?['name'] ?? ''}'.compareTo('${_products[b]?['name'] ?? ''}');
      });
    var toDecide = 0, diffs = 0, matches = 0, decided = 0, attention = 0;
    double diffValue = 0;
    for (final p in all) {
      final st = _statusOf(_byProduct[p]!);
      if (st == 'decide') toDecide++;
      if (isMatch(p)) matches++;
      if (isDecided(p)) decided++;
      if (isAttention(p)) attention++;
      final lat = _latest(_byProduct[p]!)!;
      final d = (lat['diff_qty'] as num?)?.toDouble();
      if (d != null && d.abs() >= 0.01) { diffs++; diffValue += (lat['diff_value'] as num?)?.toDouble() ?? 0; }
    }
    final q = _searchCtl.text.trim().toLowerCase();
    final products = all.where((p) {
      if (_filter == 'attention' && !isAttention(p)) return false;
      if (_filter == 'match' && !isMatch(p)) return false;
      if (_filter == 'decided' && !isDecided(p)) return false;
      if (q.isEmpty) return true;
      return '${_products[p]?['name'] ?? ''} ${_products[p]?['barcode'] ?? ''}'.toLowerCase().contains(q);
    }).toList();
    Widget filterChip(String key, String label, int n) => Padding(
          padding: const EdgeInsets.only(right: 8),
          child: ChoiceChip(label: Text('$label $n'), selected: _filter == key, onSelected: (_) => setState(() => _filter = key)),
        );
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(crossAxisAlignment: WrapCrossAlignment.center, spacing: 10, runSpacing: 6, children: [
          IconButton(onPressed: () { setState(() => _open = null); _loadCounts(); }, icon: const Icon(Icons.arrow_back)),
          Text('${c['count_no']}', style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w800)),
          Text('${_kind['${c['kind']}'] ?? ''} count  ·  ${_branchNames['${c['branch_id']}'] ?? ''}', style: const TextStyle(fontSize: 15, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
          if (c['is_practice'] == true) _chip('Practice', const Color(0xFFE0E7FF), const Color(0xFF3730A3)),
          if (status == 'recount' && !blocked) _chip('Counted once', const Color(0xFFFEF3C7), const Color(0xFF92400E)),
          if (blocked) _chip('Recount blocked', const Color(0xFFFEE2E2), const Color(0xFF991B1B)),
          if (skipped) _chip('Not recounted', const Color(0xFFFEF3C7), const Color(0xFF92400E)),
          _chip(_statusText(c, status), _statusColor(status).withOpacity(0.12), _statusColor(status)),
        ]),
        if (_whoLine('${c['id']}').isNotEmpty)
          Padding(padding: const EdgeInsets.only(left: 48, top: 2), child: Text(_whoLine('${c['id']}'), style: const TextStyle(color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
        if (skipped)
          Padding(padding: const EdgeInsets.only(left: 48, top: 2), child: Text('Recount skipped: ${c['recount_skipped_reason']}', style: const TextStyle(color: Color(0xFF92400E)))),
        const SizedBox(height: 14),
        if (status == 'voided' && c['cancelled_at'] != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Text('Cancelled by ${c['cancelled_by_name'] ?? 'someone'}: ${c['cancel_reason'] ?? ''}',
                style: const TextStyle(color: Color(0xFF991B1B), fontWeight: FontWeight.w600)),
          ),
        if (status == 'counting' || status == 'recount' || status == 'review')
          Align(
            alignment: Alignment.centerRight,
            child: OutlinedButton.icon(
              onPressed: _busy ? null : _cancelCount,
              icon: const Icon(Icons.block, size: 16),
              label: const Text('Cancel count'),
              style: OutlinedButton.styleFrom(foregroundColor: const Color(0xFF991B1B)),
            ),
          ),
        _stepper(status, skipped, blocked),
        if (blocked) ...[const SizedBox(height: 14), _blockedBanner()],
        if (status == 'counting') const Padding(padding: EdgeInsets.only(top: 10), child: Text('Storekeepers are still counting. Differences appear after they finish.', style: TextStyle(color: AppTheme.textSecondary))),
        const SizedBox(height: 14),
        if (_loadingLines)
          const Padding(padding: EdgeInsets.all(40), child: Center(child: CircularProgressIndicator()))
        else ...[
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            _stat('Items counted', '${all.length}', 'on this count'),
            const SizedBox(width: 12),
            _stat('Match the book', '$matches', matches == 0 ? 'nothing agrees yet' : 'no action needed'),
            const SizedBox(width: 12),
            _stat('Differences', '$diffs', diffs == 0 ? 'none' : '$attention need attention', color: diffs > 0 ? const Color(0xFFB45309) : null),
            const SizedBox(width: 12),
            _stat('Value of differences', 'Rs ${_moneyFmt.format(diffValue)}', status == 'recount' ? 'if the first count is right' : 'as counted', color: diffValue < 0 ? const Color(0xFF991B1B) : null),
            const SizedBox(width: 12),
            _accuracyCard(),
          ]),
          const SizedBox(height: 14),
          _card(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                SizedBox(width: 280, child: TextField(controller: _searchCtl, onChanged: (_) => setState(() {}), decoration: const InputDecoration(isDense: true, prefixIcon: Icon(Icons.search, size: 18), hintText: 'Find an item or barcode', border: OutlineInputBorder()))),
                const SizedBox(width: 14),
                filterChip('all', 'All', all.length),
                filterChip('attention', 'Need attention', attention),
                filterChip('match', 'Match', matches),
                filterChip('decided', 'Decided', decided),
                const Spacer(),
                if (status == 'review') ElevatedButton.icon(
                  onPressed: (_busy || toDecide > 0) ? null : _post,
                  icon: const Icon(Icons.publish, size: 18),
                  label: Text(toDecide > 0 ? 'Post ($toDecide to decide)' : 'Post count'),
                ),
                if (status == 'posted' && widget.isAdmin) OutlinedButton.icon(onPressed: _busy ? null : _void, icon: const Icon(Icons.undo, size: 16), label: const Text('Void')),
              ]),
              const SizedBox(height: 10),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: DataTable(
                  columnSpacing: 22,
                  columns: const [
                    DataColumn(label: Text('Item')),
                    DataColumn(label: Text('Count 1'), numeric: true),
                    DataColumn(label: Text('Recount'), numeric: true),
                    DataColumn(label: Text('Supervisor'), numeric: true),
                    DataColumn(label: Text('Book'), numeric: true),
                    DataColumn(label: Text('Difference'), numeric: true),
                    DataColumn(label: Text('Value (Rs)'), numeric: true),
                    DataColumn(label: Text('Status')),
                  ],
                  rows: [for (final p in products) _dataRow(p, status)],
                ),
              ),
              if (products.isEmpty) const Padding(padding: EdgeInsets.all(16), child: Text('Nothing matches this filter.', style: TextStyle(color: AppTheme.textSecondary))),
            ]),
          ),
        ],
      ]),
    );
  }

  DataRow _dataRow(String p, String countStatus) {
    final r = _byProduct[p]!;
    final lat = _latest(r)!;
    final s = _statusOf(r);
    final diff = (lat['diff_qty'] as num?)?.toDouble();
    final val = (lat['diff_value'] as num?)?.toDouble();
    final who = [
      for (final n in [1, 2, 3])
        if (r[n]?['counted_by'] != null && '${_userNames['${r[n]!['counted_by']}'] ?? ''}'.isNotEmpty)
          '${const {1: 'Count', 2: 'Recount', 3: 'Supervisor'}[n]}: ${_userNames['${r[n]!['counted_by']}']}',
    ].join('  ·  ');
    Widget statusCell;
    switch (s) {
      case 'ok':
        statusCell = const Text('Matches the book', style: TextStyle(color: Color(0xFF166534)));
        break;
      case 'accepted':
        statusCell = Text('Accepted: ${lat['reason'] ?? ''}', style: const TextStyle(color: Color(0xFF166534), fontWeight: FontWeight.w600));
        break;
      case 'rejected':
        statusCell = const Text('Rejected', style: TextStyle(color: Color(0xFF991B1B), fontWeight: FontWeight.w600));
        break;
      case 'wait2':
        statusCell = Text(_open?['recount_skipped_at'] != null ? 'Not recounted' : 'Counted once, waiting for recount', style: const TextStyle(color: Color(0xFFB45309)));
        break;
      case 'wait3':
        statusCell = const Text('Counted twice, waiting for supervisor', style: TextStyle(color: Color(0xFFB45309)));
        break;
      default:
        statusCell = countStatus == 'review'
            ? Row(mainAxisSize: MainAxisSize.min, children: [
                ElevatedButton(onPressed: _busy ? null : () => _decide(p, 'accepted'), child: const Text('Accept')),
                const SizedBox(width: 6),
                OutlinedButton(onPressed: _busy ? null : () => _decide(p, 'rejected'), child: const Text('Reject')),
              ])
            : Text(countStatus == 'counting' ? 'Still being counted' : 'Waiting for recount', style: const TextStyle(color: Color(0xFFB45309)));
    }
    Color? dc;
    if (diff != null && diff.abs() >= 0.01) dc = diff < 0 ? const Color(0xFFB91C1C) : const Color(0xFF166534);
    return DataRow(cells: [
      DataCell(Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('${_products[p]?['name'] ?? p}', style: const TextStyle(fontWeight: FontWeight.w600)),
        if (who.isNotEmpty) Text(who, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
      ])),
      DataCell(Text(_qty(r[1]?['counted_qty'] as num?))),
      DataCell(Text(_qty(r[2]?['counted_qty'] as num?))),
      DataCell(Text(_qty(r[3]?['counted_qty'] as num?))),
      DataCell(Text(_qty(lat['book_qty_at_count'] as num?))),
      DataCell(Text(diff == null ? '' : '${diff > 0 ? '+' : ''}${_qty(diff)}', style: TextStyle(color: dc, fontWeight: FontWeight.w700))),
      DataCell(Text(val == null ? '' : _moneyFmt.format(val))),
      DataCell(statusCell),
    ]);
  }
}
