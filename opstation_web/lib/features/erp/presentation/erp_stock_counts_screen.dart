import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/layout/main_layout.dart' show selectedBranchProvider;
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
  Map<String, dynamic>? _open;
  bool _loadingLines = false;
  // product id -> round -> line
  Map<String, Map<int, Map<String, dynamic>>> _byProduct = {};
  Map<String, Map<String, dynamic>> _products = {};
  Map<String, String> _userNames = {};
  // count id -> round -> names of the people who counted it (needs SQL 513)
  Map<String, Map<int, List<String>>> _people = {};

  @override
  void initState() {
    super.initState();
    _loadCounts();
  }

  void _snack(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  Future<void> _loadCounts() async {
    setState(() => _loading = true);
    try {
      final rows = await _c.from('stock_counts').select().eq('org_id', widget.orgId).order('created_at', ascending: false).limit(200);
      final br = await _c.from('branches').select('id, name').eq('org_id', widget.orgId);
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
      if (!mounted) return;
      setState(() {
        _people = ppl;
        _counts = (rows as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
        _branchNames = {for (final b in br as List) '${b['id']}': '${b['name']}'};
        _loading = false;
      });
    } catch (e) {
      if (mounted) setState(() => _loading = false);
      _snack(friendlyError('Could not load counts', e));
    }
  }

  Future<void> _openCount(Map<String, dynamic> c) async {
    setState(() { _open = c; _loadingLines = true; _byProduct = {}; });
    try {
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
                          child: Text(_statusLabel[st] ?? st, style: TextStyle(color: _statusColor(st), fontWeight: FontWeight.w700, fontSize: 12)),
                        ),
                      ]),
                    );
                  },
                ),
        ),
      ]),
    );
  }

  Widget _detail() {
    final c = _open!;
    final status = '${c['status']}';
    int rank(String p) {
      final st = _statusOf(_byProduct[p]!);
      return st == 'decide' ? 0 : (st == 'wait2' || st == 'wait3') ? 1 : 2;
    }
    // Items needing attention first, then by name.
    final products = _byProduct.keys.toList()
      ..sort((a, b) {
        final r = rank(a).compareTo(rank(b));
        return r != 0 ? r : '${_products[a]?['name'] ?? ''}'.compareTo('${_products[b]?['name'] ?? ''}');
      });
    var toDecide = 0;
    for (final p in products) { if (_statusOf(_byProduct[p]!) == 'decide') toDecide++; }
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          IconButton(onPressed: () { setState(() => _open = null); _loadCounts(); }, icon: const Icon(Icons.arrow_back)),
          Expanded(child: Text('${c['count_no']}  ·  ${_kind['${c['kind']}'] ?? ''}  ·  ${_branchNames['${c['branch_id']}'] ?? ''}',
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800))),
          if (status == 'recount') ...[_onceTag(), const SizedBox(width: 8)],
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(color: _statusColor(status).withOpacity(0.12), borderRadius: BorderRadius.circular(12)),
            child: Text(_statusLabel[status] ?? status, style: TextStyle(color: _statusColor(status), fontWeight: FontWeight.w700)),
          ),
          const SizedBox(width: 12),
          if (status == 'review') ElevatedButton.icon(
            onPressed: (_busy || toDecide > 0) ? null : _post,
            icon: const Icon(Icons.publish, size: 18),
            label: Text(toDecide > 0 ? 'Post ($toDecide to decide)' : 'Post count'),
          ),
          if (status == 'posted' && widget.isAdmin) OutlinedButton.icon(
            onPressed: _busy ? null : _void, icon: const Icon(Icons.undo, size: 16), label: const Text('Void')),
        ]),
        if (_whoLine('${c['id']}').isNotEmpty)
          Padding(padding: const EdgeInsets.only(top: 6), child: Text('Counted by  ${_whoLine('${c['id']}')}', style: const TextStyle(color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
        if (status == 'counting') const Padding(padding: EdgeInsets.only(top: 6), child: Text('Storekeepers are still counting. Differences appear after they finish.', style: TextStyle(color: AppTheme.textSecondary))),
        const SizedBox(height: 10),
        Expanded(
          child: _loadingLines
              ? const Center(child: CircularProgressIndicator())
              : SingleChildScrollView(
                  child: SingleChildScrollView(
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
                ),
        ),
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
        statusCell = const Text('Counted once, waiting for recount', style: TextStyle(color: Color(0xFFB45309)));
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
