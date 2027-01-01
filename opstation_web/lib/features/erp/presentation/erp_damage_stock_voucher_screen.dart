import 'package:opstation_web/core/utils/friendly_error.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:intl/intl.dart';
import '../../../core/format/money.dart';
import '../../../core/search/text_search.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/layout/main_layout.dart';
import '../../auth/auth_controller.dart';
import 'package:opstation_web/core/widgets/branch_empty_hint.dart';
import 'package:opstation_web/core/widgets/voucher_sort.dart';
import '../widgets/voucher_docs_panel.dart';
import '../../../core/widgets/product_picker.dart';
import '../services/voucher_prefix.dart';

class _DLine {
  static int _seq = 0;
  final String id = 'dl_${DateTime.now().microsecondsSinceEpoch}_${_seq++}';
  String? productId; String productLabel = '';
  final TextEditingController qtyCtrl = TextEditingController();
  final FocusNode qtyFocus = FocusNode();
  final FocusNode productFocus = FocusNode();
  double unitCostSnap = 0; double lineCostSnap = 0;
  double get qty => double.tryParse(qtyCtrl.text) ?? 0;
  void dispose() { qtyCtrl.dispose(); qtyFocus.dispose(); productFocus.dispose(); }
}

class ErpDamageStockVoucherScreen extends ConsumerStatefulWidget {
  const ErpDamageStockVoucherScreen({super.key});
  @override
  ConsumerState<ErpDamageStockVoucherScreen> createState() => _State();
}

class _State extends ConsumerState<ErpDamageStockVoucherScreen> {
  List<Map<String, dynamic>> _products = [];
  Map<String, String> _prodLabel = {};
  Map<String, double> _prodCost = {};
  bool _loadingProducts = true;

  List<Map<String, dynamic>> _vouchers = [];
  bool _loadingList = true;
  String _listSearch = '';
  bool _drawerOpen = true;

  Map<String, dynamic>? _current;
  DateTime _date = DateTime.now();
  final _reasonCtrl = TextEditingController();
  final _notesCtrl = TextEditingController();
  String _status = 'draft';
  List<_DLine> _lines = [];
  bool _saving = false;
  bool _posting = false;

  // ----- review flows (Admin Settings / the gear on this screen) -----
  // org.damage_approve_flow: BLOCKING — only approvers post; others submit for approval.
  // org.damage_supervise_flow: NON-BLOCKING — posted vouchers get a supervisor's check.
  bool _approveFlow = false, _superviseFlow = false;
  bool _canApprove = false, _canSupervise = false;
  bool _flowBusy = false;
  String _listFilter = 'all'; // all | pending

  String? get _orgId => ref.read(currentUserProvider)?.orgId;
  String? get _branchId => ref.read(selectedBranchProvider)?['id'] as String?;
  bool get _isDraft => _status != 'posted';
  bool get _isPending => _isDraft && _current?['approval_status'] == 'pending';
  /// With approval ON and this user not an approver, posting is replaced by "Submit for approval".
  bool get _mustSubmit => _approveFlow && !_canApprove;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) { _loadProducts(); _loadVouchers(); _loadFlows(); });
  }

  @override
  void dispose() {
    _reasonCtrl.dispose(); _notesCtrl.dispose();
    for (final l in _lines) {
      l.dispose();
    }
    super.dispose();
  }

  void _snack(String m) { if (!mounted) return; ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating)); }
  static String _trim(double v) { if (v == v.roundToDouble()) return v.toStringAsFixed(0); return v.toString(); }
  static String _money(num v) => money(v);

  Future<void> _loadFlows() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final cfg = await Supabase.instance.client.from('app_config').select('key,value').eq('org_id', orgId)
          .inFilter('key', ['org.damage_approve_flow', 'org.damage_approvers', 'org.damage_supervise_flow', 'org.damage_supervisors']);
      final m = {for (final r in cfg as List) r['key'] as String: (r['value'] as String? ?? '')};
      final user = ref.read(currentUserProvider);
      final admin = user?.role == WebUserRole.masterAdmin || user?.role == WebUserRole.admin || user?.role == WebUserRole.superAdmin;
      Set<String> ids(String k) => (m[k] ?? '').split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
      if (mounted) setState(() {
        _approveFlow = m['org.damage_approve_flow'] == 'true';
        _superviseFlow = m['org.damage_supervise_flow'] == 'true';
        _canApprove = admin || (user?.id != null && ids('org.damage_approvers').contains(user!.id));
        _canSupervise = admin || (user?.id != null && ids('org.damage_supervisors').contains(user!.id));
      });
    } catch (_) {}
  }

  Future<void> _audit(String action, String details) async {
    final id = _current?['id'] as String?; if (id == null) return;
    try {
      await Supabase.instance.client.from('voucher_audit_log').insert({
        'org_id': _orgId, 'voucher_type': 'DMG', 'voucher_id': id, 'action': action,
        'details': details, 'performed_by': ref.read(currentUserProvider)?.id,
      });
    } catch (_) { /* audit is best-effort */ }
  }

  void _patchCurrent(Map<String, dynamic> patch) {
    final id = _current?['id'];
    setState(() {
      _current = {...?_current, ...patch};
      final i = _vouchers.indexWhere((r) => r['id'] == id);
      if (i >= 0) _vouchers[i] = {..._vouchers[i], ...patch};
    });
    ref.invalidate(damagePendingProvider);
  }

  /// Non-approvers: save and send for approval. Nothing posts until an approver acts.
  Future<void> _submitForApproval() async {
    final id = await _save(silent: true);
    if (id == null) return;
    final user = ref.read(currentUserProvider);
    final now = DateTime.now().toUtc().toIso8601String();
    setState(() => _flowBusy = true);
    try {
      final patch = {'approval_status': 'pending', 'submitted_by': user?.id, 'submitted_at': now,
        'rejected_reason': null, 'rejected_by_name': null, 'rejected_at': null};
      await Supabase.instance.client.from('damage_vouchers').update(patch).eq('id', id);
      _patchCurrent(patch);
      await _audit('submitted', 'Submitted for approval by ${user?.name ?? user?.id ?? ''}');
      _snack('Submitted for approval');
    } catch (e) { _snack(friendlyError('Could not submit', e)); }
    if (mounted) setState(() => _flowBusy = false);
  }

  /// Approver: send a pending voucher back to its creator with a reason.
  Future<void> _sendBack() async {
    final id = _current?['id'] as String?; if (id == null || !_canApprove) return;
    final ctl = TextEditingController();
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Send back for correction?'),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        const Text('The voucher returns to a draft. Nothing is posted.'),
        const SizedBox(height: 10),
        TextField(controller: ctl, autofocus: true, decoration: const InputDecoration(labelText: 'Reason', isDense: true, border: OutlineInputBorder())),
      ]),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Send back')),
      ],
    ));
    final reason = ctl.text.trim();
    if (ok != true) return;
    if (reason.isEmpty) { _snack('Write the reason'); return; }
    final user = ref.read(currentUserProvider);
    final now = DateTime.now().toUtc().toIso8601String();
    setState(() => _flowBusy = true);
    try {
      final patch = {'approval_status': null, 'rejected_reason': reason, 'rejected_by_name': user?.name, 'rejected_at': now};
      await Supabase.instance.client.from('damage_vouchers').update(patch).eq('id', id);
      _patchCurrent(patch);
      await _audit('rejected', 'Sent back by ${user?.name ?? user?.id ?? ''}: $reason');
      _snack('Sent back');
    } catch (e) { _snack(friendlyError('Could not send back', e)); }
    if (mounted) setState(() => _flowBusy = false);
  }

  Future<void> _supervise() async {
    final id = _current?['id'] as String?; if (id == null) return;
    if (!_canSupervise) { _snack('You are not allowed to supervise'); return; }
    final user = ref.read(currentUserProvider);
    final now = DateTime.now().toUtc().toIso8601String();
    setState(() => _flowBusy = true);
    try {
      final patch = {'supervised_by': user?.id, 'supervised_at': now, 'supervised_by_name': user?.name};
      await Supabase.instance.client.from('damage_vouchers').update(patch).eq('id', id);
      _patchCurrent(patch);
      await _audit('supervised', 'Supervised by ${user?.name ?? user?.id ?? 'admin'}');
      _snack('Marked as supervised');
    } catch (e) { _snack(friendlyError('That did not save', e)); }
    if (mounted) setState(() => _flowBusy = false);
  }

  bool _needsSupervision(Map<String, dynamic> v) => _superviseFlow && v['status'] == 'posted' && v['supervised_at'] == null;
  bool _awaitingApproval(Map<String, dynamic> v) => _approveFlow && v['status'] != 'posted' && v['approval_status'] == 'pending';

  Future<void> _loadProducts() async {
    final orgId = _orgId;
    if (orgId == null) { await Future.delayed(const Duration(milliseconds: 500)); if (mounted) _loadProducts(); return; }
    try {
      final List<Map<String, dynamic>> all = [];
      int from = 0; const page = 1000;
      while (true) {
        final rows = await Supabase.instance.client.from('products')
            .select('id, name, sku, cost_price')
            .eq('org_id', orgId).eq('is_active', true).order('name').range(from, from + page - 1);
        final list = List<Map<String, dynamic>>.from(rows);
        all.addAll(list);
        if (list.length < page) break;
        from += page; if (from > 100000) break;
      }
      final items = all.map((p) => {
        'id': p['id'], 'name': p['name'], 'sku': p['sku'],
        'label': "${p['sku'] != null && (p['sku'] as String).isNotEmpty ? '${p['sku']} — ' : ''}${p['name'] ?? ''}",
      }).toList();
      final labelMap = {for (final p in items) p['id'] as String: p['label'] as String};
      final costMap = {for (final p in all) p['id'] as String: (p['cost_price'] as num? ?? 0).toDouble()};
      if (mounted) setState(() { _products = items; _prodLabel = labelMap; _prodCost = costMap; _loadingProducts = false; });
    } catch (e) { if (mounted) { _snack(friendlyError('Products load error', e)); setState(() => _loadingProducts = false); } }
  }

  List<Map<String, dynamic>> _filterProducts(String q) {
    if (q.isEmpty) return _products.take(50).toList();
    return _products.where((p) => matchesQuery('${p['label'] ?? ''}', q)).take(200).toList();
  }

  Future<void> _loadVouchers() async {
    final orgId = _orgId; if (orgId == null) return;
    setState(() => _loadingList = true);
    try {
      final rows = await Supabase.instance.client.from('damage_vouchers')
          .select().eq('org_id', orgId).order('created_at', ascending: false).limit(300);
      if (mounted) setState(() { _vouchers = List<Map<String, dynamic>>.from(rows); _loadingList = false; });
    } catch (e) { if (mounted) setState(() => _loadingList = false); }
  }

  void _newVoucher() {
    for (final l in _lines) {
      l.dispose();
    }
    setState(() {
      _current = null; _status = 'draft';
      _date = DateTime.now();
      _reasonCtrl.clear(); _notesCtrl.clear();
      _lines = [_DLine()];
      WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted && _lines.isNotEmpty) _lines.first.productFocus.requestFocus(); });
    });
  }

  Future<void> _loadVoucher(Map<String, dynamic> v) async {
    try {
      final rows = await Supabase.instance.client.from('damage_voucher_lines')
          .select().eq('voucher_id', v['id'] as String).order('line_order');
      for (final l in _lines) {
        l.dispose();
      }
      final newLines = (rows as List).map((r) {
        final l = _DLine();
        l.productId = r['product_id'] as String?;
        l.productLabel = _prodLabel[l.productId] ?? (l.productId ?? '');
        final q = (r['quantity'] as num? ?? 0).toDouble();
        if (q != 0) l.qtyCtrl.text = _trim(q);
        l.unitCostSnap = (r['unit_cost'] as num? ?? 0).toDouble();
        l.lineCostSnap = (r['line_cost'] as num? ?? 0).toDouble();
        return l;
      }).toList();
      if (mounted) {
        setState(() {
        _current = v;
        _status = v['status'] as String? ?? 'draft';
        final ds = v['voucher_date'] as String?;
        _date = ds != null ? DateTime.tryParse(ds) ?? DateTime.now() : DateTime.now();
        _reasonCtrl.text = v['reason'] as String? ?? '';
        _notesCtrl.text = v['notes'] as String? ?? '';
        _lines = newLines.isEmpty ? [_DLine()] : newLines;
      });
      }
    } catch (e) { _snack(friendlyError('Could not load', e)); }
  }

  double get _estTotal => _lines.fold(0.0, (s, l) => s + l.qty * (_prodCost[l.productId] ?? 0));

  Future<String?> _save({bool silent = false}) async {
    final orgId = _orgId; if (orgId == null) { _snack('Not authenticated'); return null; }
    if (!_isDraft) { _snack('Posted vouchers cannot be edited'); return _current?['id'] as String?; }
    if (_branchId == null) { _snack('No branch selected — pick one in the sidebar'); return null; }
    final lines = _lines.where((l) => l.productId != null && l.qty > 0).toList();
    if (lines.isEmpty) { _snack('Add at least one damaged item'); return null; }
    if (_reasonCtrl.text.trim().isEmpty) { _snack('Enter a reason for the damage'); return null; }
    final userId = ref.read(currentUserProvider)?.id ?? '';
    setState(() => _saving = true);
    String? resultId;
    try {
      final client = Supabase.instance.client;
      String vId, num;
      final dateStr = DateFormat('yyyy-MM-dd').format(_date);
      if (_current == null) {
        final ex = await client.from('damage_vouchers').select('voucher_number').eq('org_id', orgId)
            .like('voucher_number', '${await VoucherPrefix.of(orgId)}DMG-${_date.year}-%');
        int mx = 0;
        for (final r in (ex as List)) {
          final n = int.tryParse((r['voucher_number'] as String? ?? '').split('-').last) ?? 0;
          if (n > mx) mx = n;
        }
        num = '${await VoucherPrefix.of(orgId)}DMG-${_date.year}-' + (mx + 1).toString().padLeft(4, '0');
        vId = 'dmg_' + DateTime.now().millisecondsSinceEpoch.toString();
        await client.from('damage_vouchers').insert({
          'id': vId, 'org_id': orgId, 'branch_id': _branchId, 'voucher_number': num,
          'voucher_date': dateStr, 'status': 'draft', 'is_locked': false,
          'reason': _reasonCtrl.text.trim(), 'notes': _notesCtrl.text.trim(),
          'created_by': userId, 'created_at': DateTime.now().toUtc().toIso8601String(),
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        });
      } else {
        vId = _current!['id'] as String; num = _current!['voucher_number'] as String? ?? '';
        await client.from('damage_vouchers').update({
          'branch_id': _branchId, 'voucher_date': dateStr,
          'reason': _reasonCtrl.text.trim(), 'notes': _notesCtrl.text.trim(),
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        }).eq('id', vId);
      }
      await client.from('damage_voucher_lines').delete().eq('voucher_id', vId);
      for (var i = 0; i < lines.length; i++) {
        await client.from('damage_voucher_lines').insert({
          'id': vId + '_l' + i.toString(), 'voucher_id': vId,
          'product_id': lines[i].productId, 'quantity': lines[i].qty, 'line_order': i,
        });
      }
      resultId = vId;
      final updated = await client.from('damage_vouchers').select().eq('id', vId).single();
      if (mounted) setState(() => _current = updated);
      if (!silent) _snack('Damage voucher $num saved (draft)');
      await _loadVouchers();
    } catch (e) { _snack('Save failed: ' + e.toString()); }
    if (mounted) setState(() => _saving = false);
    return resultId;
  }

  Future<void> _post() async {
    if (!_isDraft) return;
    if (_mustSubmit) { _snack('This write-off must be approved before it posts. Use Submit for approval.'); return; }
    final id = await _save(silent: true);
    if (id == null) return;
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: Text(_isPending ? 'Approve and post this write-off?' : 'Post damage write-off?'),
      content: const Text('The damaged stock will be removed from inventory (FIFO) and its cost written off to Inventory Adjustment. This posts to the General Ledger and cannot be edited afterward.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.pop(ctx, true), style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary), child: Text(_isPending ? 'Approve & Post' : 'Post')),
      ],
    ));
    if (ok != true) return;
    setState(() => _posting = true);
    try {
      final client = Supabase.instance.client;
      final u = ref.read(currentUserProvider);
      await client.from('damage_vouchers').update({
        'is_locked': true,
        if (_approveFlow) ...{
          'approval_status': 'approved', 'approved_by': u?.id, 'approved_by_name': u?.name,
          'approved_at': DateTime.now().toUtc().toIso8601String(),
        },
      }).eq('id', id);
      final res = await client.rpc('post_damage_voucher', params: {'p_id': id});
      _snack(res?.toString() ?? 'Posted');
      final updated = await client.from('damage_vouchers').select().eq('id', id).single();
      if (mounted) setState(() { _current = updated; _status = updated['status'] as String? ?? 'posted'; });
      await _loadVouchers();
      await _loadVoucher(updated);
      ref.invalidate(damagePendingProvider);
    } catch (e) { _snack('Post failed: ' + e.toString()); }
    if (mounted) setState(() => _posting = false);
  }

  Future<void> _delete() async {
    if (_current == null) return;
    if (!_isDraft) { _snack('Posted vouchers cannot be deleted'); return; }
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Delete draft?'),
      content: const Text('This draft damage voucher will be permanently deleted.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.pop(ctx, true), style: ElevatedButton.styleFrom(backgroundColor: Colors.red), child: const Text('Delete')),
      ],
    ));
    if (ok != true) return;
    try {
      await Supabase.instance.client.from('damage_vouchers').delete().eq('id', _current!['id'] as String);
      _snack('Draft deleted');
      ref.invalidate(damagePendingProvider);
      _newVoucher();
      await _loadVouchers();
    } catch (e) { _snack(friendlyError('Delete failed', e)); }
  }

  void _addLine() => setState(() => _lines.add(_DLine()));

  /// Product picker window (same as the order screens): type to search, up/down, Enter to pick.
  /// After a pick the cursor jumps to the quantity; Enter in the quantity moves to the next line's product.
  Future<void> _pickFor(int i) async {
    if (i >= _lines.length || !_isDraft) return;
    final p = await pickProduct(context, _products, title: 'Select product');
    if (p == null || p.isEmpty || !mounted || i >= _lines.length) return;
    setState(() { _lines[i].productId = p['id'] as String?; _lines[i].productLabel = p['label'] as String? ?? ''; });
    WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted && i < _lines.length) _lines[i].qtyFocus.requestFocus(); });
  }

  void _qtyDone(int i) {
    if (i >= _lines.length) return;
    if (_lines[i].productId == null || _lines[i].qty <= 0) return;
    if (i == _lines.length - 1) setState(() => _lines.add(_DLine()));
    final n = i + 1;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || n >= _lines.length) return;
      if (_lines[n].productId == null) { _pickFor(n); } else { _lines[n].qtyFocus.requestFocus(); }
    });
  }
  void _removeLine(int i) => setState(() { _lines[i].dispose(); _lines.removeAt(i); });

  @override
  Widget build(BuildContext context) {
    final filtered = _vouchers.where((v) =>
      matchesQuery('${v['voucher_number'] ?? ''} ${v['reason'] ?? ''}', _listSearch) &&
      (_listFilter != 'pending' || _awaitingApproval(v) || _needsSupervision(v))).toList();
    final pendingCount = _vouchers.where((v) => _awaitingApproval(v) || _needsSupervision(v)).length;

    return Container(color: AppTheme.background, child: Row(children: [
      if (_drawerOpen) Container(width: 300,
        decoration: const BoxDecoration(color: Colors.white, border: Border(right: BorderSide(color: AppTheme.border))),
        child: Column(children: [
          Container(padding: const EdgeInsets.fromLTRB(10, 10, 10, 8),
            decoration: const BoxDecoration(color: Colors.white, border: Border(bottom: BorderSide(color: AppTheme.border))),
            child: Column(children: [
              Row(children: [
                const Expanded(child: Text('Damage Vouchers', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700))),
                ElevatedButton.icon(icon: const Icon(Icons.add, size: 13), label: const Text('New', style: TextStyle(fontSize: 11)),
                  style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4), minimumSize: Size.zero),
                  onPressed: _newVoucher),
              ]),
              const SizedBox(height: 8),
              TextField(decoration: const InputDecoration(hintText: 'Search...', prefixIcon: Icon(Icons.search, size: 15), isDense: true),
                onChanged: (v) => setState(() => _listSearch = v)),
              if (_approveFlow || _superviseFlow) Padding(padding: const EdgeInsets.only(top: 8), child: Row(children: [
                ChoiceChip(label: const Text('All', style: TextStyle(fontSize: 11)), selected: _listFilter == 'all', visualDensity: VisualDensity.compact,
                  onSelected: (_) => setState(() => _listFilter = 'all')),
                const SizedBox(width: 6),
                ChoiceChip(label: Text(_approveFlow ? 'Needs action ($pendingCount)' : 'Pending supervision ($pendingCount)', style: const TextStyle(fontSize: 11)),
                  selected: _listFilter == 'pending', visualDensity: VisualDensity.compact,
                  onSelected: (_) => setState(() => _listFilter = 'pending')),
              ])),
            ])),
          Expanded(child: _loadingList ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
            : filtered.isEmpty ? const Center(child: BranchEmptyHint('No damage vouchers yet', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)))
            : VoucherSortedList(items: filtered, builder: (vsRows) => ListView.builder(itemCount: vsRows.length, itemBuilder: (_, i) {
                final v = vsRows[i]; final sel = _current?['id'] == v['id'];
                final posted = (v['status'] as String? ?? 'draft') == 'posted';
                final awaiting = _awaitingApproval(v);
                return InkWell(onTap: () => _loadVoucher(v), child: Container(
                  color: sel ? AppTheme.primary.withOpacity(0.07) : null,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      Expanded(child: Text(v['voucher_number'] as String? ?? '', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: sel ? AppTheme.primary : AppTheme.textPrimary))),
                      if (_needsSupervision(v)) Padding(padding: const EdgeInsets.only(right: 4), child: Container(padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(color: Colors.blue.withOpacity(0.12), borderRadius: BorderRadius.circular(3)),
                        child: Text('To supervise', style: TextStyle(fontSize: 9, color: Colors.blue.shade700, fontWeight: FontWeight.w700)))),
                      Container(padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(color: (posted ? Colors.green : (awaiting ? Colors.blue : Colors.orange)).withOpacity(0.13), borderRadius: BorderRadius.circular(3)),
                        child: Text(posted ? 'Posted' : (awaiting ? 'Pending approval' : 'Draft'), style: TextStyle(fontSize: 9, color: posted ? Colors.green.shade700 : (awaiting ? Colors.blue.shade700 : Colors.orange.shade800), fontWeight: FontWeight.w700))),
                    ]),
                    const SizedBox(height: 2),
                    Text(v['reason'] as String? ?? '', style: TextStyle(fontSize: 11, color: sel ? AppTheme.primary : AppTheme.textSecondary), overflow: TextOverflow.ellipsis),
                    Text('${v['voucher_date'] ?? ''}  ·  ${_money((v['total_cost'] as num? ?? 0))}', style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
                  ]),
                ));
              }))),
        ])),

      Expanded(child: Column(children: [
        Container(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: const BoxDecoration(color: Colors.white, border: Border(bottom: BorderSide(color: AppTheme.border))),
          child: Row(children: [
            IconButton(icon: Icon(_drawerOpen ? Icons.chevron_left : Icons.chevron_right, size: 18), onPressed: () => setState(() => _drawerOpen = !_drawerOpen), padding: EdgeInsets.zero, visualDensity: VisualDensity.compact),
            const SizedBox(width: 8),
            Expanded(child: Text(_current?['voucher_number'] as String? ?? 'New Damage Voucher', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700))),
            if (!_isDraft) Container(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(color: Colors.green.withOpacity(0.13), borderRadius: BorderRadius.circular(4)),
              child: Text('Posted', style: TextStyle(fontSize: 11, color: Colors.green.shade700, fontWeight: FontWeight.w700))),
            if (_isPending) Container(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(color: Colors.blue.withOpacity(0.13), borderRadius: BorderRadius.circular(4)),
              child: Text('Pending approval', style: TextStyle(fontSize: 11, color: Colors.blue.shade700, fontWeight: FontWeight.w700))),
            if (_isDraft && _current != null) IconButton(icon: const Icon(Icons.delete_outline, color: Colors.red, size: 20), onPressed: _delete, tooltip: 'Delete draft'),
            const SizedBox(width: 8),
            if (_isDraft) OutlinedButton.icon(
              icon: _saving ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.save_outlined, size: 16),
              label: const Text('Save draft'),
              onPressed: _saving || _posting || _flowBusy ? null : () => _save()),
            const SizedBox(width: 8),
            if (_isPending && _canApprove) ...[
              OutlinedButton.icon(
                icon: const Icon(Icons.undo, size: 16), label: const Text('Send back'),
                onPressed: _saving || _posting || _flowBusy ? null : _sendBack),
              const SizedBox(width: 8),
            ],
            if (_isDraft && _mustSubmit) ElevatedButton.icon(
              icon: _flowBusy ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)) : const Icon(Icons.send_outlined, size: 16),
              label: Text(_isPending ? 'Resubmit' : 'Submit for approval'),
              style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10)),
              onPressed: _saving || _posting || _flowBusy ? null : _submitForApproval),
            if (_isDraft && !_mustSubmit) ElevatedButton.icon(
              icon: _posting ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)) : const Icon(Icons.check_circle_outline, size: 16),
              label: Text(_isPending ? 'Approve & Post' : 'Post'),
              style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10)),
              onPressed: _saving || _posting || _flowBusy ? null : _post),
            if (_superviseFlow && !_isDraft && _current != null && _current!['supervised_at'] == null && _canSupervise) ...[
              const SizedBox(width: 8),
              ElevatedButton.icon(
                icon: _flowBusy ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)) : const Icon(Icons.verified_outlined, size: 16),
                label: const Text('Supervise'),
                style: ElevatedButton.styleFrom(backgroundColor: Colors.blue.shade700, padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10)),
                onPressed: _flowBusy ? null : _supervise),
            ],
          ])),
        Expanded(child: _loadingProducts
          ? const Center(child: Column(mainAxisSize: MainAxisSize.min, children: [CircularProgressIndicator(), SizedBox(height: 12), Text('Loading...', style: TextStyle(color: AppTheme.textSecondary))]))
          : SingleChildScrollView(padding: const EdgeInsets.all(20), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            ..._flowBanners(),
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(width: 220, child: _labeled('Branch', _readonlyBox((ref.watch(selectedBranchProvider)?['name'] as String?) ?? '—'))),
              const SizedBox(width: 16),
              SizedBox(width: 150, child: _labeled('Date', _dateField())),
              const SizedBox(width: 16),
              Expanded(child: _labeled('Reason *', TextField(controller: _reasonCtrl, enabled: _isDraft,
                decoration: const InputDecoration(hintText: 'e.g. Water damage, breakage in transit', isDense: true, border: OutlineInputBorder(), enabledBorder: OutlineInputBorder(), contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 12))))),
            ]),
            const SizedBox(height: 10),
            _labeled('Notes', TextField(controller: _notesCtrl, enabled: _isDraft, minLines: 1, maxLines: 3,
              decoration: const InputDecoration(hintText: 'Optional detail', isDense: true, border: OutlineInputBorder(), enabledBorder: OutlineInputBorder(), contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 12)))),
            const SizedBox(height: 20),
            _summaryCard(),
            const SizedBox(height: 20),
            _linesSection(),
            const SizedBox(height: 20),
            _attachments(),
            const SizedBox(height: 30),
          ]))),
      ])),
    ]));
  }

  Widget _banner(Color c, IconData icon, String text) => Container(
    width: double.infinity, margin: const EdgeInsets.only(bottom: 14),
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
    decoration: BoxDecoration(color: c.withOpacity(0.10), borderRadius: BorderRadius.circular(8), border: Border.all(color: c.withOpacity(0.35))),
    child: Row(children: [
      Icon(icon, size: 16, color: c), const SizedBox(width: 8),
      Expanded(child: Text(text, style: TextStyle(fontSize: 12, color: c, fontWeight: FontWeight.w600))),
    ]));

  List<Widget> _flowBanners() {
    final c = _current; if (c == null) return const [];
    String when(dynamic v) { final d = DateTime.tryParse('${v ?? ''}')?.toLocal(); return d == null ? '' : ' · ${DateFormat('d MMM yyyy, h:mm a').format(d)}'; }
    final out = <Widget>[];
    if (_isDraft && c['rejected_reason'] != null && c['approval_status'] == null) {
      out.add(_banner(Colors.red.shade700, Icons.reply, 'Sent back by ${c['rejected_by_name'] ?? 'approver'}${when(c['rejected_at'])}: ${c['rejected_reason']}'));
    }
    if (_isPending) {
      out.add(_banner(Colors.blue.shade700, Icons.hourglass_top,
          _canApprove ? 'Submitted for approval — review it, then Approve & Post, or Send back with a reason.'
                      : 'Awaiting approval. Nothing has been posted yet. You can still edit and resubmit.'));
    }
    if (!_isDraft && c['approved_by_name'] != null && c['approval_status'] == 'approved') {
      out.add(_banner(Colors.green.shade700, Icons.check_circle_outline, 'Approved by ${c['approved_by_name']}${when(c['approved_at'])}'));
    }
    if (_superviseFlow && !_isDraft) {
      out.add(c['supervised_at'] != null
          ? _banner(Colors.green.shade700, Icons.verified, 'Supervised${(c['supervised_by_name'] as String?)?.isNotEmpty == true ? ' by ${c['supervised_by_name']}' : ''}${when(c['supervised_at'])}')
          : _banner(Colors.orange.shade800, Icons.pending_actions, _canSupervise ? 'Awaiting supervision — use the Supervise button above.' : 'Awaiting supervision.'));
    }
    return out;
  }

  /// Attachments: photos (from the camera or the gallery) and PDFs, kept with the voucher.
  Widget _attachments() {
    final c = _current;
    if (c == null) {
      return Container(
        width: double.infinity, padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
        child: Row(children: [
          const Icon(Icons.attach_file, size: 18, color: AppTheme.textSecondary), const SizedBox(width: 8),
          const Expanded(child: Text('Attachments — photos of the damage, by camera or file. Save the draft once to start attaching.', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
          OutlinedButton.icon(icon: const Icon(Icons.save_outlined, size: 15), label: const Text('Save draft'), onPressed: _saving ? null : () => _save()),
        ]));
    }
    final supervised = c['supervised_at'] != null;
    return VoucherDocsPanel(
      voucherType: 'DMG',
      voucherId: c['id'] as String,
      voucherNumber: c['voucher_number'] as String? ?? 'DMG',
      bucket: 'si-documents',
      orgId: _orgId ?? '',
      userId: ref.read(currentUserProvider)?.id,
      // Draft: open. Posted: attaching stays open while supervision is on, removal stops once supervised.
      canWrite: _isDraft || _superviseFlow,
      canRemove: _isDraft || (_superviseFlow && !supervised),
      onAudit: (action, fileName) => _audit(action, fileName),
    );
  }

  Widget _labeled(String label, Widget child) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Text(label, style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
    const SizedBox(height: 4), child,
  ]);

  Widget _readonlyBox(String text) => Container(width: double.infinity,
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
    decoration: BoxDecoration(color: AppTheme.background, borderRadius: BorderRadius.circular(4), border: Border.all(color: const Color(0xFFE0E0E0))),
    child: Text(text, style: const TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis));

  Widget _dateField() => InkWell(
    onTap: _isDraft ? () async {
      final d = await showDatePicker(context: context, initialDate: _date, firstDate: DateTime(2020), lastDate: DateTime(2100));
      if (d != null) setState(() => _date = d);
    } : null,
    child: Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
      decoration: BoxDecoration(borderRadius: BorderRadius.circular(4), border: Border.all(color: const Color(0xFFE0E0E0))),
      child: Row(children: [
        Expanded(child: Text(DateFormat('yyyy-MM-dd').format(_date), style: const TextStyle(fontSize: 12))),
        const Icon(Icons.calendar_today_outlined, size: 13, color: AppTheme.textSecondary),
      ])));

  Widget _summaryCard() {
    final posted = !_isDraft;
    final total = posted ? (_current?['total_cost'] as num? ?? 0).toDouble() : _estTotal;
    return Container(padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
      child: Row(children: [
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(posted ? 'Written off (posted, actual FIFO)' : 'Write-off (estimate — actual FIFO computed at posting)',
            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: posted ? Colors.green.shade700 : AppTheme.textSecondary)),
          const SizedBox(height: 6),
          const Text('Posts Dr Inventory Adjustment / Cr Inventory for the cost of damaged stock.', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
        ])),
        Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
          const Text('Total write-off', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
          const SizedBox(height: 3),
          Text(_money(total), style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: Colors.red.shade600)),
        ]),
      ]));
  }

  Widget _linesSection() {
    return Container(
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
      child: Column(children: [
        Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(color: AppTheme.background, borderRadius: const BorderRadius.vertical(top: Radius.circular(10))),
          child: Row(children: const [
            SizedBox(width: 6, height: 14),
            Text('Damaged Items', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
            SizedBox(width: 10),
            Expanded(child: Text('Pick the products and quantities being written off.', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary), overflow: TextOverflow.ellipsis)),
          ])),
        Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border))),
          child: Row(children: const [
            SizedBox(width: 26, child: Text('#', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
            Expanded(child: Text('Product', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
            SizedBox(width: 12),
            SizedBox(width: 110, child: Text('Quantity', textAlign: TextAlign.right, style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
            SizedBox(width: 12),
            SizedBox(width: 120, child: Text('Cost', textAlign: TextAlign.right, style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
            SizedBox(width: 30),
          ])),
        for (var i = 0; i < _lines.length; i++)
          Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
            decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border.withOpacity(0.4)))),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(width: 26, child: Padding(padding: const EdgeInsets.only(top: 8), child: Text('${i + 1}', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)))),
              Expanded(child: _isDraft
                ? _ProductCell(label: _lines[i].productLabel, focus: _lines[i].productFocus, onOpen: () => _pickFor(i))
                : Padding(padding: const EdgeInsets.only(top: 8), child: Text(_lines[i].productLabel, style: const TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis))),
              const SizedBox(width: 12),
              SizedBox(width: 110, child: _isDraft
                ? TextField(controller: _lines[i].qtyCtrl, focusNode: _lines[i].qtyFocus, textAlign: TextAlign.right, textInputAction: TextInputAction.next, onSubmitted: (_) => _qtyDone(i),
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
                    decoration: const InputDecoration(hintText: '0', isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 9),
                      border: OutlineInputBorder(borderSide: BorderSide(color: Color(0xFFE0E0E0))), enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: Color(0xFFE0E0E0)))),
                    style: const TextStyle(fontSize: 12), onChanged: (_) => setState(() {}))
                : Padding(padding: const EdgeInsets.only(top: 8), child: Text(_trim(_lines[i].qty), textAlign: TextAlign.right, style: const TextStyle(fontSize: 12)))),
              const SizedBox(width: 12),
              SizedBox(width: 120, child: Padding(padding: const EdgeInsets.only(top: 8), child: Text(
                _isDraft ? _money(_lines[i].qty * (_prodCost[_lines[i].productId] ?? 0)) : _money(_lines[i].lineCostSnap),
                textAlign: TextAlign.right, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)))),
              SizedBox(width: 30, child: _isDraft ? IconButton(icon: const Icon(Icons.close, size: 14, color: Colors.red), onPressed: () => _removeLine(i), padding: EdgeInsets.zero, visualDensity: VisualDensity.compact) : const SizedBox()),
            ])),
        if (_isDraft) Padding(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Align(alignment: Alignment.centerLeft,
            child: TextButton.icon(icon: const Icon(Icons.add, size: 14), label: const Text('Add item', style: TextStyle(fontSize: 12)), onPressed: _addLine))),
      ]),
    );
  }
}

/// Product cell: looks like a field; click, Enter or Space opens the product picker window.
class _ProductCell extends StatelessWidget {
  final String label; final FocusNode focus; final VoidCallback onOpen;
  const _ProductCell({required this.label, required this.focus, required this.onOpen});
  @override
  Widget build(BuildContext context) {
    final picked = label.isNotEmpty;
    return Focus(
      focusNode: focus,
      onKeyEvent: (n, e) {
        if (e is KeyDownEvent && (e.logicalKey == LogicalKeyboardKey.enter || e.logicalKey == LogicalKeyboardKey.numpadEnter || e.logicalKey == LogicalKeyboardKey.space)) {
          onOpen(); return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Builder(builder: (ctx) {
        final f = Focus.of(ctx).hasFocus;
        return InkWell(
          onTap: () { focus.requestFocus(); onOpen(); },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
            decoration: BoxDecoration(borderRadius: BorderRadius.circular(4),
              border: Border.all(color: f ? AppTheme.primary : (picked ? Colors.green : const Color(0xFFE0E0E0)), width: f ? 2 : 1)),
            child: Row(children: [
              Expanded(child: Text(picked ? label : 'Select product…', overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: picked ? null : AppTheme.textSecondary))),
              Icon(picked ? Icons.check_circle : Icons.search, size: 14, color: picked ? Colors.green : AppTheme.textSecondary),
            ]),
          ),
        );
      }),
    );
  }
}
