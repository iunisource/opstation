import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:intl/intl.dart';
import '../../../core/format/money.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/search/text_search.dart';
import '../../../core/layout/main_layout.dart';
import '../../../core/layout/collapsible_list_pane.dart';
import '../../auth/auth_controller.dart';
import '../services/voucher_pdf.dart';
import '../services/voucher_meta.dart';
import '../widgets/voucher_docs_panel.dart';
import '../../../core/utils/friendly_error.dart';
import 'package:opstation_web/core/widgets/branch_empty_hint.dart';
import 'package:opstation_web/core/widgets/voucher_sort.dart';
import '../../../core/format/time_format.dart';
import '../services/voucher_prefix.dart';
import '../widgets/remarks_field.dart';

/// Sales Return Invoice (SRI) — Stage 2 of sales return flow.
/// Created from a confirmed SRN. User sets price + discount per item.
/// "Issue Invoice" → stock added back to inventory + SRN locked.
class ErpSalesReturnInvoicesScreen extends ConsumerStatefulWidget {
  const ErpSalesReturnInvoicesScreen({super.key, this.focusId});
  final String? focusId;
  @override ConsumerState<ErpSalesReturnInvoicesScreen> createState() => _ErpSalesReturnInvoicesScreenState();
}

class _ErpSalesReturnInvoicesScreenState extends ConsumerState<ErpSalesReturnInvoicesScreen> {
  List<Map<String, dynamic>> _invoices = [];
  String? _selectedId;
  Map<String, dynamic> _detail = {};
  List<Map<String, dynamic>> _items = [];
  Map<String, TextEditingController> _priceCtrl = {};
  Map<String, TextEditingController> _discCtrl  = {};
  final TextEditingController _remarksCtrl = TextEditingController();
  bool _remarksSaving = false;
  VoucherMeta _meta = VoucherMeta();
  bool _listLoading = true;
  bool _detailLoading = false;
  String _search = '';
  String _filter = 'all';
  String _supFilter = 'all'; // supervision filter: all | yes | no
  bool _superviseFlow = false; // org.sri_supervise_flow: non-blocking admin supervise mark
  bool _superviseBusy = false;
  final Set<String> _supSelected = {}; // SRI ids ticked for selected-bulk supervise

  @override void initState() { super.initState(); _loadList(); _loadPriceEditPolicy(); _loadDateEditPolicy(); _loadSuperviseFlow(); _loadReasonRequired(); WidgetsBinding.instance.addPostFrameCallback((_) => _openFocus()); }

  String? _focusDone;
  @override
  void didUpdateWidget(covariant ErpSalesReturnInvoicesScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.focusId != oldWidget.focusId) _openFocus();
  }

  /// Deep link (?focus=<id>) from a notification / email: open that record.
  Future<void> _openFocus() async {
    final id = widget.focusId;
    if (id == null || id.isEmpty || id == _focusDone || !mounted) return;
    _focusDone = id;
    await _loadDetail(id);
  }

  @override void dispose() { for (final c in _priceCtrl.values) {
    c.dispose();
  } for (final c in _discCtrl.values) {
    c.dispose();
  } _remarksCtrl.dispose(); super.dispose(); }

  // Reason / remarks: editable while the invoice is a draft or unlocked. Once it is issued and locked, the
  // reason can be written ONE time if it is still empty (older invoices included); after that it stays
  // as written until the invoice is unlocked. They don't change any amount. Shown on the print and in the ledger.
  bool get _remarksEmpty => ((_detail['remarks'] as String?) ?? '').trim().isEmpty;
  bool get _canEditRemarks => !_isVoided && (_isDraft || !_isLocked || _remarksEmpty);

  Future<void> _saveRemarks({bool quiet = false}) async {
    final id = _detail['id'] as String?; if (id == null) return;
    final v = _remarksCtrl.text.trim();
    if (v == ((_detail['remarks'] as String?) ?? '').trim()) return;
    if (!_isDraft && _isLocked && v.isEmpty) { if (!quiet) _showSnack('Write the reason first'); return; }
    setState(() => _remarksSaving = true);
    try {
      await Supabase.instance.client.from('sales_return_invoices')
          .update({'remarks': v.isEmpty ? null : v, 'updated_at': DateTime.now().toUtc().toIso8601String()}).eq('id', id);
      _detail['remarks'] = v.isEmpty ? null : v;
      await _logAudit(id, 'edited', v.isEmpty ? 'Remarks cleared' : 'Remarks: $v');
      if (!quiet) _showSnack(!_isDraft && _isLocked ? 'Reason saved. It stays as written until the invoice is unlocked.' : 'Remarks saved');
    } catch (e) { _showSnack(friendlyError('Remarks did not save', e)); }
    if (mounted) setState(() => _remarksSaving = false);
  }

  String? get _orgId => ref.read(currentUserProvider)?.orgId;
  String? get _branchId => ref.read(selectedBranchProvider)?['id'] as String?;
  bool get _isLocked => _detail['is_locked'] as bool? ?? false;
  bool get _isVoided => _detail['is_voided'] as bool? ?? false;
  bool get _isDraft  => !_isLocked;
  bool get _canDelete { final r = ref.read(currentUserProvider)?.role; return r == WebUserRole.masterAdmin || r == WebUserRole.admin; }
  bool get _canUnlock { final r = ref.read(currentUserProvider)?.role; return r == WebUserRole.masterAdmin || r == WebUserRole.admin; }
  bool get _isAdmin { final r = ref.read(currentUserProvider)?.role; return r == WebUserRole.masterAdmin || r == WebUserRole.admin; }

  // Admin toggle org.sri_reason_required: when ON, a reason (Remarks) must be written before issuing.
  bool _reasonRequired = false;
  Future<void> _loadReasonRequired() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final c = await Supabase.instance.client.from('app_config').select('value')
          .eq('org_id', orgId).eq('key', 'org.sri_reason_required').maybeSingle();
      final on = (c?['value'] as String?) == 'true';
      if (mounted && on != _reasonRequired) setState(() => _reasonRequired = on);
    } catch (_) {}
  }

  Future<void> _loadSuperviseFlow() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final c = await Supabase.instance.client.from('app_config').select('value')
          .eq('org_id', orgId).eq('key', 'org.sri_supervise_flow').maybeSingle();
      final on = (c?['value'] as String?) == 'true';
      if (mounted && on != _superviseFlow) setState(() => _superviseFlow = on);
    } catch (_) {}
  }

  // Admin toggle org.sri_price_edit: when ON, only the users listed in
  // org.sri_price_edit_users may edit prices/discounts on a draft SRI.
  // Admins/master admins always can. When OFF (default), everyone can.
  bool _priceEditAllowed = true;
  Future<void> _loadPriceEditPolicy() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final rows = await Supabase.instance.client
          .from('app_config')
          .select('key, value')
          .eq('org_id', orgId)
          .inFilter('key', ['org.sri_price_edit', 'org.sri_price_edit_users']);
      final cfg = {for (final r in rows as List) r['key'] as String: (r['value'] as String? ?? '')};
      bool allowed = true;
      if (cfg['org.sri_price_edit'] == 'true') {
        final role = ref.read(currentUserProvider)?.role;
        if (role == WebUserRole.masterAdmin || role == WebUserRole.admin) {
          allowed = true;
        } else {
          final uid = ref.read(currentUserProvider)?.id;
          final ids = (cfg['org.sri_price_edit_users'] ?? '')
              .split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toSet();
          allowed = uid != null && ids.contains(uid);
        }
      }
      if (mounted && allowed != _priceEditAllowed) setState(() => _priceEditAllowed = allowed);
    } catch (_) {/* fail open: keep current behavior */}
  }
  bool get _canEditPrices => _isDraft && _priceEditAllowed;

  // Admin toggle org.sri_date_editable: when ON, the users listed in
  // org.sri_date_edit_users may change the date on a DRAFT SRI. Admins always
  // can. Once issued the date is fixed (it is already posted to the ledger).
  bool _dateEditAllowed = false;
  Future<void> _loadDateEditPolicy() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final rows = await Supabase.instance.client
          .from('app_config').select('key, value').eq('org_id', orgId)
          .inFilter('key', ['org.sri_date_editable', 'org.sri_date_edit_users']);
      final cfg = {for (final r in rows as List) r['key'] as String: (r['value'] as String? ?? '')};
      bool allowed = false;
      if (cfg['org.sri_date_editable'] == 'true') {
        final uid = ref.read(currentUserProvider)?.id;
        final ids = (cfg['org.sri_date_edit_users'] ?? '')
            .split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toSet();
        allowed = uid != null && ids.contains(uid);
      }
      if (mounted && allowed != _dateEditAllowed) setState(() => _dateEditAllowed = allowed);
    } catch (_) {}
  }
  bool get _canEditDate => (_isAdmin || _dateEditAllowed) && _isDraft && !_isVoided;

  Future<void> _pickDate() async {
    if (!_canEditDate) { _showSnack('The date can only be changed on a draft invoice by allowed users.'); return; }
    final cur = _detail['voucher_date'] != null ? DateTime.tryParse(_detail['voucher_date'] as String) : null;
    final picked = await showDatePicker(context: context, initialDate: cur ?? DateTime.now(),
        firstDate: DateTime(2020), lastDate: DateTime(2100));
    if (picked == null) return;
    final iso = DateFormat('yyyy-MM-dd').format(picked);
    try {
      await Supabase.instance.client.from('sales_return_invoices')
          .update({'voucher_date': iso, 'updated_at': DateTime.now().toUtc().toIso8601String()}).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'date_changed', 'Voucher date set to $iso');
      if (mounted) {
        setState(() {
        _detail['voucher_date'] = iso;
        final i = _invoices.indexWhere((r) => r['id'] == _detail['id']);
        if (i >= 0) _invoices[i]['voucher_date'] = iso;
      });
      }
      _showSnack('Date changed');
    } catch (e) { _showSnack(friendlyError('The date could not be changed', e)); }
  }

  // One message at a time: a new one replaces any still showing or queued
  // (repeated messages used to stack up and keep reappearing).
  void _showSnack(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating));
  }

  void _initCtrls() {
    for (final c in _priceCtrl.values) {
      c.dispose();
    }
    for (final c in _discCtrl.values) {
      c.dispose();
    }
    _priceCtrl = {}; _discCtrl = {};
    for (final it in _items) {
      final id = it['id'] as String;
      _priceCtrl[id] = TextEditingController(text: ((it['unit_price'] as num?)?.toStringAsFixed(2) ?? '0.00'));
      _discCtrl[id]  = TextEditingController(text: ((it['discount']   as num?)?.toStringAsFixed(2) ?? '0.00'));
    }
  }

  Future<void> _loadList() async {
    final orgId = _orgId; final branchId = _branchId; if (orgId == null) return;
    setState(() => _listLoading = true);
    try {
      var q = Supabase.instance.client.from('sales_return_invoices')
          .select('id,voucher_number,voucher_date,grand_total,is_locked,is_voided,status,customer_id,srn_id,supervised_at,customers(shop_name),sales_returns(voucher_number)')
          .eq('org_id', orgId);
      if (branchId != null) q = q.eq('branch_id', branchId);
      final r = await q.order('voucher_date', ascending: false).order('voucher_number', ascending: false).limit(2000);
      setState(() { _invoices = List<Map<String, dynamic>>.from(r); _listLoading = false; });
    } catch (e) { _showSnack(friendlyError('Could not load', e)); setState(() => _listLoading = false); }
  }

  Future<void> _loadDetail(String id) async {
    setState(() { _detailLoading = true; _selectedId = id; });
    try {
      final client = Supabase.instance.client;
      final inv = await client.from('sales_return_invoices')
          .select('*,customers(shop_name,code,address,contact_person,phone),branches(name),sales_returns(voucher_number)')
          .eq('id', id).single();
      final items = await client.from('sales_return_invoice_items')
          .select('*,products(name,sku),uoms(abbreviation)').eq('invoice_id', id);
      final meta = await VoucherMeta.fetch(orgId: _orgId ?? '', customerId: inv['customer_id'] as String?, createdById: inv['created_by'] as String?);
      setState(() { _detail = Map<String, dynamic>.from(inv); _items = List<Map<String, dynamic>>.from(items); _meta = meta; _detailLoading = false; _initCtrls(); _remarksCtrl.text = (inv['remarks'] as String?) ?? ''; });
    } catch (e) { _showSnack(friendlyError('Could not open this', e)); setState(() => _detailLoading = false); }
  }

  Future<void> _logAudit(String id, String action, String? details) async {
    try {
      await Supabase.instance.client.from('voucher_audit_log').insert({
        'org_id': _orgId, 'voucher_id': id, 'voucher_type': 'SRI',
        'action': action, 'details': details, 'performed_by': ref.read(currentUserProvider)?.id,
      });
    } catch (_) {}
  }

  // ── Supervision: a NON-BLOCKING admin review mark (org.sri_supervise_flow).
  // Independent of issuing/posting — the invoice posts regardless of supervision.
  Future<void> _supervise() async {
    if (!_isAdmin) { _showSnack('Only admins can supervise'); return; }
    if (_superviseBusy) return;
    setState(() => _superviseBusy = true);
    final userId = ref.read(currentUserProvider)?.id;
    final userName = ref.read(currentUserProvider)?.name;
    final now = DateTime.now().toUtc().toIso8601String();
    String? sigUrl; String? stampUrl;
    try { final u = await Supabase.instance.client.from('users').select('signature_url').eq('id', userId ?? '').maybeSingle(); sigUrl = u?['signature_url'] as String?; } catch (_) {}
    try { final s = await Supabase.instance.client.from('app_config').select('value').eq('org_id', _orgId ?? '').eq('key', 'org.stamp_url').maybeSingle(); stampUrl = s?['value'] as String?; } catch (_) {}
    try {
      await Supabase.instance.client.from('sales_return_invoices').update({
        'supervised_by': userId, 'supervised_at': now,
        'supervised_by_name': userName,
        'supervised_signature_url': sigUrl,
        'supervised_stamp_url': stampUrl,
        'updated_at': now,
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'supervised', 'Supervised by ${userName ?? userId ?? 'admin'}');
      if (mounted) {
        setState(() {
        _detail['supervised_by'] = userId; _detail['supervised_at'] = now;
        _detail['supervised_by_name'] = userName;
        _detail['supervised_signature_url'] = sigUrl;
        _detail['supervised_stamp_url'] = stampUrl;
        final idx = _invoices.indexWhere((r) => r['id'] == _detail['id']);
        if (idx >= 0) _invoices[idx]['supervised_at'] = now;
      });
      }
      ref.invalidate(sriSupervisePendingProvider);
      _showSnack('Marked as supervised');
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
    finally { if (mounted) setState(() => _superviseBusy = false); }
  }

  // ── Bulk supervision: mark pending (unsupervised, non-voided) SRIs supervised
  // in one action. With [onlyIds] it supervises just the ticked selection;
  // otherwise every pending SRI in the current list.
  Future<void> _bulkSupervise({Set<String>? onlyIds}) async {
    if (!_isAdmin) { _showSnack('Only admins can supervise'); return; }
    if (_superviseBusy) return;
    final ids = _invoices
        .where((i) => i['supervised_at'] == null && i['is_voided'] != true)
        .map((i) => i['id'] as String)
        .where((id) => onlyIds == null || onlyIds.contains(id))
        .toList();
    if (ids.isEmpty) { _showSnack('Nothing pending to supervise'); return; }
    final scope = onlyIds == null ? 'all' : 'selected';
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: Text(onlyIds == null ? 'Supervise all pending?' : 'Supervise selected?'),
      content: Text('Mark $scope ${ids.length} pending sales return invoice(s) as supervised? '
          'This is a review mark only — it does not affect the ledger or the return.'),
      actions: [
        TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: Text('Supervise ${ids.length}')),
      ],
    ));
    if (ok != true) return;
    setState(() => _superviseBusy = true);
    final userId = ref.read(currentUserProvider)?.id;
    final userName = ref.read(currentUserProvider)?.name;
    final now = DateTime.now().toUtc().toIso8601String();
    String? sigUrl; String? stampUrl;
    try { final u = await Supabase.instance.client.from('users').select('signature_url').eq('id', userId ?? '').maybeSingle(); sigUrl = u?['signature_url'] as String?; } catch (_) {}
    try { final s = await Supabase.instance.client.from('app_config').select('value').eq('org_id', _orgId ?? '').eq('key', 'org.stamp_url').maybeSingle(); stampUrl = s?['value'] as String?; } catch (_) {}
    try {
      for (var i = 0; i < ids.length; i += 100) {
        final chunk = ids.sublist(i, i + 100 > ids.length ? ids.length : i + 100);
        await Supabase.instance.client.from('sales_return_invoices').update({
          'supervised_by': userId, 'supervised_at': now,
          'supervised_by_name': userName,
          'supervised_signature_url': sigUrl,
          'supervised_stamp_url': stampUrl,
          'updated_at': now,
        }).inFilter('id', chunk);
        try {
          await Supabase.instance.client.from('voucher_audit_log').insert([
            for (final id in chunk)
              {
                'org_id': _orgId, 'voucher_type': 'SRI', 'voucher_id': id,
                'action': 'supervised',
                'details': 'Bulk supervised by ${userName ?? userId ?? 'admin'}',
                'performed_by': userId,
              }
          ]);
        } catch (_) { /* audit is best-effort */ }
      }
      if (mounted) {
        setState(() {
        final idset = ids.toSet();
        for (final inv in _invoices) {
          if (idset.contains(inv['id'])) {
            inv['supervised_at'] = now; inv['supervised_by'] = userId; inv['supervised_by_name'] = userName;
          }
        }
        if (_detail.isNotEmpty && idset.contains(_detail['id'])) {
          _detail['supervised_by'] = userId; _detail['supervised_at'] = now;
          _detail['supervised_by_name'] = userName;
          _detail['supervised_signature_url'] = sigUrl;
          _detail['supervised_stamp_url'] = stampUrl;
        }
        _supSelected.clear();
      });
      }
      ref.invalidate(sriSupervisePendingProvider);
      _showSnack('Supervised ${ids.length} sales return invoice(s)');
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
    finally { if (mounted) setState(() => _superviseBusy = false); }
  }

  Future<void> _clearSupervision() async {
    if (!_isAdmin) return;
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Clear supervision?'),
      content: const Text('Remove the supervised mark on this invoice? This does not affect the ledger or the return.'),
      actions: [TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Clear'))],
    ));
    if (ok != true) return;
    try {
      await Supabase.instance.client.from('sales_return_invoices').update({
        'supervised_by': null, 'supervised_at': null,
        'supervised_by_name': null, 'supervised_signature_url': null, 'supervised_stamp_url': null,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'unsupervised', null);
      if (mounted) {
        setState(() {
        _detail['supervised_by'] = null; _detail['supervised_at'] = null;
        _detail['supervised_by_name'] = null; _detail['supervised_signature_url'] = null; _detail['supervised_stamp_url'] = null;
        final idx = _invoices.indexWhere((r) => r['id'] == _detail['id']);
        if (idx >= 0) _invoices[idx]['supervised_at'] = null;
      });
      }
      ref.invalidate(sriSupervisePendingProvider);
      _showSnack('Supervision cleared');
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _createNew() async {
    final orgId = _orgId; final branchId = _branchId;
    if (orgId == null || branchId == null) { _showSnack('Select a branch first'); return; }
    try {
      final srns = await Supabase.instance.client.from('sales_returns')
          .select('id,voucher_number,voucher_date,customer_id,remarks,customers(shop_name)')
          .eq('org_id', orgId).eq('branch_id', branchId)
          .eq('is_locked', true).neq('status', 'invoiced')
          .order('voucher_date', ascending: false);
      if ((srns as List).isEmpty) { _showSnack('No confirmed SRNs available. Confirm an SRN first.'); return; }
      final picked = await showDialog<Map<String, dynamic>?>(context: context,
          builder: (_) => _SrnPickerDialog(srns: List<Map<String, dynamic>>.from(srns)));
      if (picked == null) return;
      await _createFromSrn(picked);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _createFromSrn(Map<String, dynamic> srn) async {
    final orgId = _orgId; final branchId = _branchId; if (orgId == null || branchId == null) return;
    setState(() => _detailLoading = true);
    try {
      final existing = await Supabase.instance.client.from('sales_return_invoices').select('id,voucher_number').eq('srn_id', srn['id'] as String);
      if ((existing as List).isNotEmpty) { setState(() => _detailLoading = false); _showSnack('SRI ${existing.first['voucher_number']} already exists for this SRN'); return; }
      final srnItems = await Supabase.instance.client.from('sales_return_items').select('*').eq('return_id', srn['id'] as String);
      if ((srnItems as List).isEmpty) { setState(() => _detailLoading = false); _showSnack('SRN has no items'); return; }
      final pids = [for (final si in srnItems) si['product_id'] as String];
      final prods = pids.isEmpty ? <Map<String, dynamic>>[] : List<Map<String, dynamic>>.from(
          await Supabase.instance.client.from('products').select('id,selling_price').inFilter('id', pids));
      final priceMap = {for (final p in prods) p['id'] as String: (p['selling_price'] as num?)?.toDouble() ?? 0};
      final year = DateTime.now().year;
      final nextNum = await Supabase.instance.client.rpc('next_voucher_number', params: {'p_org_id': orgId, 'p_branch_id': branchId, 'p_type': 'SRI', 'p_year': year});
      final vNum = '${await VoucherPrefix.of(orgId)}SRI-$year-${nextNum.toString().padLeft(4, '0')}';
      final invId = 'sri_${DateTime.now().millisecondsSinceEpoch}';
      await Supabase.instance.client.from('sales_return_invoices').insert({
        'id': invId, 'org_id': orgId, 'branch_id': branchId,
        'voucher_number': vNum, 'voucher_date': DateFormat('yyyy-MM-dd').format(DateTime.now()),
        'srn_id': srn['id'], 'customer_id': srn['customer_id'],
        'subtotal': 0, 'discount_total': 0, 'grand_total': 0,
        'remarks': ((srn['remarks'] as String?) ?? '').trim().isEmpty ? null : (srn['remarks'] as String).trim(),
        'status': 'draft', 'is_locked': false, 'created_by': ref.read(currentUserProvider)?.id,
      });
      // All lines in ONE insert: either every SRN line lands on the SRI or none
      // does. (Line-by-line inserts could stop half way — e.g. 68 of 89 lines —
      // and the "SRI already exists" guard then blocked a retry.)
      final stamp = DateTime.now().microsecondsSinceEpoch;
      var n = 0;
      final lines = <Map<String, dynamic>>[
        for (final si in srnItems)
          {
            'id': 'srii_${stamp}_${n++}',
            'invoice_id': invId, 'srn_item_id': si['id'],
            'product_id': si['product_id'], 'uom_id': si['uom_id'],
            'quantity': si['quantity'],
            'unit_price': si['is_foc'] == true ? 0 : (priceMap[si['product_id']] ?? 0), 'discount': 0,
            'line_total': si['is_foc'] == true ? 0 : ((si['quantity'] as num?)?.toDouble() ?? 0) * (priceMap[si['product_id']] ?? 0),
            if (si['is_foc'] == true) 'is_foc': true,
          },
      ];
      try {
        await Supabase.instance.client.from('sales_return_invoice_items').insert(lines);
      } catch (e) {
        // Roll back the empty header so the SRI can simply be generated again.
        try { await Supabase.instance.client.from('sales_return_invoice_items').delete().eq('invoice_id', invId); } catch (_) {}
        try { await Supabase.instance.client.from('sales_return_invoices').delete().eq('id', invId); } catch (_) {}
        rethrow;
      }
      final got = await Supabase.instance.client.from('sales_return_invoice_items').select('id').eq('invoice_id', invId);
      if ((got as List).length != srnItems.length) {
        _showSnack('Warning: SRN has ${srnItems.length} lines but the SRI saved ${got.length}. Please report this.');
      }
      await _logAudit(invId, 'created', 'SRI $vNum from SRN ${srn['voucher_number']}');
      _showSnack('$vNum created — enter prices then issue');
      await _loadList(); _loadDetail(invId);
    } catch (e) { setState(() => _detailLoading = false); _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _saveItemPrice(String itemId) async {
    if (!_canEditPrices) {
      // Only explain when it's a draft (where prices could be edited with access).
      if (_isDraft && !_priceEditAllowed) _showSnack('Price editing is restricted — ask an admin for access');
      return;
    }
    final price = double.tryParse(_priceCtrl[itemId]?.text ?? '') ?? 0;
    final disc  = (double.tryParse(_discCtrl[itemId]?.text ?? '') ?? 0).clamp(0.0, 100.0);
    final qty   = (_items.firstWhere((i) => i['id'] == itemId, orElse: () => {})['quantity'] as num?)?.toDouble() ?? 0;
    final lt    = qty * price * (1 - disc / 100);
    try {
      await Supabase.instance.client.from('sales_return_invoice_items').update({'unit_price': price, 'discount': disc, 'line_total': lt}).eq('id', itemId);
      setState(() { final idx = _items.indexWhere((i) => i['id'] == itemId); if (idx >= 0) { _items[idx]['unit_price'] = price; _items[idx]['discount'] = disc; _items[idx]['line_total'] = lt; } });
      await _recalcTotals();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _recalcTotals() async {
    double subtotal = 0, discount = 0;
    for (final it in _items) {
      final qty = (it['quantity'] as num?)?.toDouble() ?? 0;
      final price = (it['unit_price'] as num?)?.toDouble() ?? 0;
      final disc = (it['discount'] as num?)?.toDouble() ?? 0;
      subtotal += qty * price; discount += qty * price * (disc / 100);
    }
    final grand = subtotal - discount;
    try {
      await Supabase.instance.client.from('sales_return_invoices').update({'subtotal': subtotal, 'discount_total': discount, 'grand_total': grand, 'updated_at': DateTime.now().toUtc().toIso8601String()}).eq('id', _detail['id']);
      setState(() { _detail['subtotal'] = subtotal; _detail['discount_total'] = discount; _detail['grand_total'] = grand; final idx = _invoices.indexWhere((r) => r['id'] == _detail['id']); if (idx >= 0) _invoices[idx]['grand_total'] = grand; });
    } catch (_) {}
  }

  Future<void> _issueInvoice() async {
    if (_items.isEmpty) { _showSnack('No items'); return; }
    await _loadReasonRequired(); // pick up a toggle changed since this screen opened
    if (_reasonRequired) {
      final reason = _remarksCtrl.text.trim().isNotEmpty ? _remarksCtrl.text.trim() : ((_detail['remarks'] as String?) ?? '').trim();
      if (reason.isEmpty) { _showSnack('Write the reason for the return in Remarks before issuing'); return; }
    }
    // Only flush edited prices when this user is allowed to edit them —
    // otherwise the guard inside _saveItemPrice would snack once per line.
    if (_canEditPrices) {
      for (final it in _items.where((i) => i['is_foc'] != true)) {
        await _saveItemPrice(it['id'] as String);
      }
    }
    for (final it in _items) {
      if (it['is_foc'] == true) continue; // free goods carry no price
      final price = (it['unit_price'] as num?)?.toDouble() ?? 0;
      if (price <= 0) { _showSnack('Unit price for "${it['products']?['name'] ?? 'item'}" must be greater than 0'); return; }
    }
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Issue Sales Return Invoice?'),
      content: const Text('The return will be posted to the ledger and the invoice locked. Stock was already returned to inventory when the SRN was confirmed. This cannot be undone.'),
      actions: [TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.success), onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Issue'))],
    ));
    if (ok != true) return;
    await _saveRemarks(quiet: true); // the ledger line takes its text from the remarks
    final userId = ref.read(currentUserProvider)?.id;
    final invId = _detail['id'] as String;
    final srnId = _detail['srn_id'] as String?;
    try {
      // Lock SRI — the sri_autopost trigger posts the GL on this update.
      // Stock is NOT moved here; it moved when the SRN was confirmed.
      await Supabase.instance.client.from('sales_return_invoices').update({'status': 'issued', 'is_locked': true, 'locked_by': userId, 'locked_at': DateTime.now().toUtc().toIso8601String(), 'updated_at': DateTime.now().toUtc().toIso8601String()}).eq('id', invId);
      // Flip SRN to invoiced + lock
      if (srnId != null) {
        await Supabase.instance.client.from('sales_returns').update({'status': 'invoiced', 'is_locked': true, 'locked_by': userId, 'locked_at': DateTime.now().toUtc().toIso8601String(), 'updated_at': DateTime.now().toUtc().toIso8601String()}).eq('id', srnId);
      }
      await _logAudit(invId, 'issued', 'Return posted to ledger');
      _showSnack('Invoice issued — return posted to the ledger');
      _loadDetail(invId); _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _toggleLock() async {
    if (_isLocked && !_canUnlock) { _showSnack('Only admins can unlock'); return; }
    final newLocked = !_isLocked;
    final userId = ref.read(currentUserProvider)?.id;
    try {
      await Supabase.instance.client.from('sales_return_invoices').update({'is_locked': newLocked, 'locked_by': newLocked ? userId : null, 'locked_at': newLocked ? DateTime.now().toUtc().toIso8601String() : null, 'updated_at': DateTime.now().toUtc().toIso8601String()}).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, newLocked ? 'locked' : 'unlocked', null);
      _showSnack(newLocked ? 'Locked' : 'Unlocked');
      _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _void() async {
    if (!_canDelete) return;
    if (_isVoided) { _showSnack('Already voided'); return; }
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Void Sales Return Invoice?'),
      content: Text('Void ${_detail['voucher_number']}?\n\nThe ledger entries will be reversed and the SRN restored so it can be re-invoiced or voided. The record is kept for the audit trail; this cannot be undone.'),
      actions: [TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger), onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Void'))],
    ));
    if (ok != true) return;
    final userId = ref.read(currentUserProvider)?.id;
    try {
      // Flip is_voided — the void_sri trigger reverses the GL on this update.
      // Stock is not touched here; it belongs to the SRN.
      await Supabase.instance.client.from('sales_return_invoices').update({
        'is_voided': true, 'voided_at': DateTime.now().toUtc().toIso8601String(), 'voided_by': userId,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      final srnId = _detail['srn_id'] as String?;
      if (srnId != null) { await Supabase.instance.client.from('sales_returns').update({'status': 'saved', 'is_locked': true, 'updated_at': DateTime.now().toUtc().toIso8601String()}).eq('id', srnId); }
      await _logAudit(_detail['id'] as String, 'voided', 'SRI voided; GL reversed; SRN restored');
      _showSnack('Voided — ledger reversed, SRN restored');
      _loadDetail(_detail['id'] as String); _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _print() async {
    final user = ref.read(currentUserProvider);
    final cust = _detail['customers'] as Map?;
    final srnVoucher = _detail['sales_returns']?['voucher_number'] as String?;
    await VoucherPdf.printVoucher(
      watermark: VoucherPdf.docMark(_detail),
      voucherNumber: _detail['voucher_number'] as String? ?? '-',
      voucherTypeLabel: 'Sales Return Invoice',
      orgName: user?.orgName ?? 'Opstation',
      branchName: _detail['branches']?['name'] as String?,
      date: _detail['voucher_date'] != null ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : null,
      customerOrSupplier: cust?['shop_name'] as String? ?? 'Walk-in',
      customerAddress: cust?['address'] as String?,
      customerContact: cust?['contact_person'] as String?,
      customerPhone: cust?['phone'] as String?,
      salespersonName: _meta.salespersonName,
      focLines: _items.any((it) => it['is_foc'] == true)
          ? _items.where((it) => it['is_foc'] == true).map((it) => VoucherLine(product: it['products']?['name'] as String? ?? '-', sku: it['products']?['sku'] as String?, uom: it['uoms']?['abbreviation'] as String?, qty: (it['quantity'] as num?)?.toDouble() ?? 0)).toList()
          : null,
      lines: _items.where((it) => it['is_foc'] != true).map((it) { final qty = (it['quantity'] as num?)?.toDouble() ?? 0; final price = (it['unit_price'] as num?)?.toDouble() ?? 0; final disc = (it['discount'] as num?)?.toDouble() ?? 0; final lt = (it['line_total'] as num?)?.toDouble() ?? qty * price * (1 - disc / 100); return VoucherLine(product: it['products']?['name'] as String? ?? '-', sku: it['products']?['sku'] as String?, uom: it['uoms']?['abbreviation'] as String?, qty: qty, unitPrice: price, discountPct: disc, lineTotal: lt); }).toList(),
      subtotal: (_detail['subtotal'] as num?)?.toDouble() ?? 0,
      discountTotal: (_detail['discount_total'] as num?)?.toDouble() ?? 0,
      grandTotal: (_detail['grand_total'] as num?)?.toDouble() ?? 0,
      preparedBy: _meta.preparedBy, footerNote: _meta.footerNote,
      relatedRefs: srnVoucher != null ? {'SRN #': srnVoucher} : null,
      remarks: (() { final r = _remarksCtrl.text.trim().isNotEmpty ? _remarksCtrl.text.trim() : ((_detail['remarks'] as String?) ?? '').trim(); return r.isEmpty ? null : r; })(),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(selectedBranchProvider, (_, __) { _selectedId = null; _detail = {}; _items = []; _loadList(); });
    return Container(color: AppTheme.background, child: CollapsibleListPane(
      paneWidth: 360,
      detailActive: _selectedId != null,
      onBack: () => setState(() { _selectedId = null; _detail = {}; _items = []; }),
      listChild: _buildList(),
      detailChild: _selectedId == null
          ? const Center(child: Text('Select or create a Sales Return Invoice', style: TextStyle(fontSize: 16, color: AppTheme.textSecondary)))
          : _buildDetail(),
    ));
  }

  Widget _buildList() {
    final q = _search.toLowerCase().trim();
    final filtered = _invoices.where((r) {
      final matchSearch = matchesQuery('${r['voucher_number'] ?? ''} ${r['customers']?['shop_name'] ?? ''} ${r['sales_returns']?['voucher_number'] ?? ''}', q);
      final locked = r['is_locked'] as bool? ?? false;
      final voided = r['is_voided'] == true;
      final matchFilter = _filter == 'all'
          || (_filter == 'voided' && voided)
          || (!voided && ((_filter == 'draft' && !locked) || (_filter == 'issued' && locked)));
      bool matchSup = true;
      if (_superviseFlow && _supFilter != 'all') {
        final sup = r['supervised_at'] != null;
        matchSup = _supFilter == 'yes' ? sup : !sup && r['is_voided'] != true;
      }
      return matchSearch && matchFilter && matchSup;
    }).toList();
    final supPending = _invoices.where((r) => r['supervised_at'] == null && r['is_voided'] != true).length;
    return Container(decoration: const BoxDecoration(border: Border(right: BorderSide(color: AppTheme.border))), child: Column(children: [
      Padding(padding: const EdgeInsets.fromLTRB(20, 24, 20, 12), child: Row(children: [
        const Expanded(child: Text('Sales Return Invoices', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700))),
        IconButton(icon: const Icon(Icons.add_circle, color: AppTheme.primary, size: 32), onPressed: _createNew, tooltip: 'New SRI'),
      ])),
      Padding(padding: const EdgeInsets.symmetric(horizontal: 20), child: TextField(
        decoration: const InputDecoration(hintText: 'Search SRI / SRN / customer…', prefixIcon: Icon(Icons.search, size: 18), isDense: true),
        onChanged: (v) => setState(() => _search = v))),
      const SizedBox(height: 8),
      Padding(padding: const EdgeInsets.symmetric(horizontal: 20), child: Row(children: [
        _SriTab(label: 'All',    value: 'all',    current: _filter, onTap: (v) => setState(() => _filter = v)),
        const SizedBox(width: 6),
        _SriTab(label: 'Draft',  value: 'draft',  current: _filter, onTap: (v) => setState(() => _filter = v)),
        const SizedBox(width: 6),
        _SriTab(label: 'Issued', value: 'issued', current: _filter, onTap: (v) => setState(() => _filter = v)),
        const SizedBox(width: 6),
        _SriTab(label: 'Voided', value: 'voided', current: _filter, onTap: (v) => setState(() => _filter = v)),
      ])),
      if (_superviseFlow && _isAdmin) ...[
        const SizedBox(height: 8),
        Padding(padding: const EdgeInsets.symmetric(horizontal: 20), child: Row(children: [
          const Text('Supervision', style: TextStyle(fontSize: 10.5, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
          const SizedBox(width: 8),
          Expanded(child: Wrap(spacing: 6, runSpacing: 6, children: [
            _SriTab(label: 'All', value: 'all', current: _supFilter, onTap: (v) => setState(() => _supFilter = v)),
            _SriTab(label: 'Supervised', value: 'yes', current: _supFilter, onTap: (v) => setState(() => _supFilter = v)),
            _SriTab(label: 'Pending${supPending > 0 ? ' ($supPending)' : ''}', value: 'no', current: _supFilter, onTap: (v) => setState(() => _supFilter = v)),
          ])),
        ])),
        if (supPending > 0) Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
          child: SizedBox(width: double.infinity, child: OutlinedButton.icon(
            onPressed: _superviseBusy ? null : () => _bulkSupervise(),
            icon: _superviseBusy
                ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.done_all, size: 16),
            label: Text('Supervise all pending ($supPending)', style: const TextStyle(fontSize: 12)),
          )),
        ),
        if (_supSelected.isNotEmpty) Padding(
          padding: const EdgeInsets.fromLTRB(20, 6, 20, 0),
          child: SizedBox(width: double.infinity, child: ElevatedButton.icon(
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, foregroundColor: Colors.white),
            onPressed: _superviseBusy ? null : () => _bulkSupervise(onlyIds: _supSelected.toSet()),
            icon: const Icon(Icons.playlist_add_check, size: 16),
            label: Text('Supervise selected (${_supSelected.length})', style: const TextStyle(fontSize: 12)),
          )),
        ),
      ],
      const SizedBox(height: 12),
      Expanded(child: _listLoading ? const Center(child: CircularProgressIndicator())
          : filtered.isEmpty ? const Center(child: BranchEmptyHint('No invoices yet.', style: TextStyle(color: AppTheme.textSecondary)))
          : VoucherSortedList(items: filtered, builder: (vsRows) => ListView.separated(itemCount: vsRows.length, separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (_, i) {
                final r = vsRows[i]; final sel = r['id'] == _selectedId;
                final locked = r['is_locked'] as bool? ?? false;
                final voided = r['is_voided'] as bool? ?? false;
                final badgeText = voided ? 'voided' : (locked ? 'issued' : 'draft');
                final badgeColor = voided ? AppTheme.danger : (locked ? AppTheme.success : Colors.orange);
                return ListTile(dense: true, selected: sel, selectedTileColor: AppTheme.primary.withOpacity(0.06),
                  title: Row(children: [
                    Expanded(child: Text(r['voucher_number'] as String? ?? '-', style: TextStyle(fontWeight: FontWeight.w700, color: sel ? AppTheme.primary : null, decoration: voided ? TextDecoration.lineThrough : null))),
                    if (_superviseFlow && _isAdmin && r['supervised_at'] == null && !voided) ...[
                      InkWell(
                        onTap: () => setState(() {
                          final id = r['id'] as String;
                          if (_supSelected.contains(id)) { _supSelected.remove(id); } else { _supSelected.add(id); }
                        }),
                        child: Tooltip(
                          message: _supSelected.contains(r['id']) ? 'Selected for supervision' : 'Tick to supervise',
                          child: Icon(
                            _supSelected.contains(r['id']) ? Icons.check_box : Icons.check_box_outline_blank,
                            size: 16, color: _supSelected.contains(r['id']) ? AppTheme.primary : Colors.orange),
                        ),
                      ),
                      const SizedBox(width: 6),
                    ] else if (_superviseFlow && r['supervised_at'] == null && !voided) ...[
                      const Tooltip(message: 'Awaiting supervision', child: Icon(Icons.verified_user_outlined, size: 14, color: Colors.orange)),
                      const SizedBox(width: 4),
                    ],
                    Container(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2), decoration: BoxDecoration(color: badgeColor.withOpacity(0.12), borderRadius: BorderRadius.circular(4)), child: Text(badgeText, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: badgeColor))),
                  ]),
                  subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                    Text(r['customers']?['shop_name'] as String? ?? 'Walk-in', style: const TextStyle(fontSize: 11)),
                    if (r['sales_returns']?['voucher_number'] != null) Text('← ${r['sales_returns']['voucher_number']}', style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
                  ]),
                  trailing: Text(money(r['grand_total'] as num?), style: const TextStyle(fontWeight: FontWeight.w700, color: AppTheme.primary)),
                  onTap: () => _loadDetail(r['id'] as String));
              }))),
    ]));
  }

  // Sized by the DETAIL pane's own width (not the screen's): next to the list
  // on a tablet the pane can be narrow even when the screen is not, and a
  // one-line header then pushed the action buttons off the edge, where they
  // could not be tapped.
  Widget _buildDetail() {
    if (_detailLoading) return const Center(child: CircularProgressIndicator());
    return LayoutBuilder(builder: (_, box) => _detailBody(box.maxWidth));
  }

  Widget _detailBody(double paneWidth) {
    final cust = _detail['customers'] as Map?;
    final srnVoucher = _detail['sales_returns']?['voucher_number'] as String?;
    final narrow = paneWidth < 640;
    final title = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(_detail['voucher_number'] as String? ?? '-', style: TextStyle(fontSize: narrow ? 18 : 22, fontWeight: FontWeight.w700)),
      const Text('Sales Return Invoice', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, letterSpacing: 1.2)),
    ]);
    final actions = <Widget>[
          if (!_isVoided && _isDraft) ...[
            ElevatedButton.icon(icon: const Icon(Icons.check_circle_outline, size: 16), label: const Text('Issue Invoice'),
                style: ElevatedButton.styleFrom(backgroundColor: AppTheme.success), onPressed: _issueInvoice),
            const SizedBox(width: 8),
          ],
          if (!_isVoided && (!_isDraft || _canUnlock))
            IconButton(icon: Icon(_isLocked ? Icons.lock_open : Icons.lock_outline, color: _isLocked ? Colors.orange : AppTheme.textSecondary),
                tooltip: _isLocked ? 'Unlock (admin)' : 'Lock', onPressed: _toggleLock),
          if (_superviseFlow && _isAdmin && !_isVoided) ...[
            if (_detail['supervised_at'] == null)
              OutlinedButton.icon(
                icon: _superviseBusy
                    ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.verified_user_outlined, size: 16, color: AppTheme.primary),
                label: const Text('Supervise'),
                style: OutlinedButton.styleFrom(foregroundColor: AppTheme.primary, side: const BorderSide(color: AppTheme.primary)),
                onPressed: _superviseBusy ? null : _supervise)
            else
              TextButton.icon(
                icon: const Icon(Icons.verified, size: 16, color: AppTheme.success),
                label: const Text('Supervised', style: TextStyle(color: AppTheme.success)),
                onPressed: _clearSupervision),
            const SizedBox(width: 4),
          ],
          if (_canEditDate) IconButton(icon: const Icon(Icons.edit_calendar_outlined, color: AppTheme.textSecondary), tooltip: 'Change date', onPressed: _pickDate),
          IconButton(icon: const Icon(Icons.print_outlined, color: AppTheme.textSecondary), onPressed: _print),
          if (_canDelete && !_isVoided) IconButton(icon: const Icon(Icons.block, color: AppTheme.danger), tooltip: 'Void', onPressed: _void),
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Container(padding: EdgeInsets.fromLTRB(narrow ? 12 : 24, narrow ? 10 : 16, narrow ? 12 : 24, narrow ? 10 : 16), decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border))),
        child: narrow
            ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                title,
                const SizedBox(height: 6),
                Wrap(runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: actions),
              ])
            : Row(children: [
                title,
                const SizedBox(width: 12),
                // Buttons wrap onto a second line instead of running off the edge.
                Expanded(child: Wrap(alignment: WrapAlignment.end, crossAxisAlignment: WrapCrossAlignment.center, runSpacing: 4, children: actions)),
              ])),
      Expanded(child: SingleChildScrollView(padding: EdgeInsets.all(narrow ? 12 : 24), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 12, runSpacing: 8, children: [
          _SriChip(label: 'Customer', value: cust?['shop_name'] as String? ?? 'Walk-in'),
          InkWell(
            onTap: _canEditDate ? _pickDate : null,
            borderRadius: BorderRadius.circular(6),
            child: _SriChip(label: 'Date', value: (_detail['voucher_date'] != null ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : '-') + (_canEditDate ? '  ✎' : '')),
          ),
          _SriChip(label: 'Branch', value: _detail['branches']?['name'] as String? ?? '-'),
          if (srnVoucher != null) _SriChip(label: 'SRN #', value: srnVoucher),
          _SriChip(label: 'Status', value: _isVoided ? 'voided' : (_isLocked ? 'issued' : 'draft')),
          if (_isLocked) Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6), decoration: BoxDecoration(color: Colors.orange.withOpacity(0.1), borderRadius: BorderRadius.circular(6), border: Border.all(color: Colors.orange.withOpacity(0.4))), child: const Row(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.lock_outline, size: 12, color: Colors.orange), SizedBox(width: 4), Text('Locked', style: TextStyle(fontSize: 11, color: Colors.orange, fontWeight: FontWeight.w600))])),
        ]),
        _SriInfoStrip(address: cust?['address'] as String?, contact: cust?['contact_person'] as String?, phone: cust?['phone'] as String?, salesperson: _meta.salespersonName, preparedBy: _meta.preparedBy),
        if (_superviseFlow && !_isVoided) Container(margin: const EdgeInsets.only(top: 12), padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: (_detail['supervised_at'] != null ? AppTheme.success : Colors.orange).withOpacity(0.07),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: (_detail['supervised_at'] != null ? AppTheme.success : Colors.orange).withOpacity(0.3))),
          child: Row(children: [
            Icon(_detail['supervised_at'] != null ? Icons.verified : Icons.hourglass_top, size: 16,
                color: _detail['supervised_at'] != null ? AppTheme.success : Colors.orange),
            const SizedBox(width: 8),
            Expanded(child: Text(
              _detail['supervised_at'] != null
                  ? 'Supervised by ${_detail['supervised_by_name'] ?? 'admin'} on ${DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(_detail['supervised_at'] as String).toLocal())}.'
                  : (_isAdmin
                      ? 'Awaiting supervision. Review this invoice, then tap "Supervise" above. (Non-blocking — it posts regardless.)'
                      : 'Awaiting admin supervision. This does not block posting.'),
              style: TextStyle(fontSize: 12, color: _detail['supervised_at'] != null ? AppTheme.success : Colors.orange))),
          ])),
        if (_isDraft) Container(margin: const EdgeInsets.only(top: 12), padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(color: AppTheme.success.withOpacity(0.07), borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.success.withOpacity(0.25))),
          child: const Row(children: [Icon(Icons.edit_note, size: 15, color: AppTheme.success), SizedBox(width: 8), Expanded(child: Text('Enter selling prices and discounts, then click "Issue Invoice" to return stock to inventory.', style: TextStyle(fontSize: 12, color: AppTheme.success)))])),
        const SizedBox(height: 16),
        Container(decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
          child: Column(children: [
            if (narrow)
              Container(width: double.infinity, padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10), decoration: const BoxDecoration(color: AppTheme.background, borderRadius: BorderRadius.vertical(top: Radius.circular(8))),
                child: Text('Items (${_items.length})', style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary)))
            else
            Container(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10), decoration: const BoxDecoration(color: AppTheme.background, borderRadius: BorderRadius.vertical(top: Radius.circular(8))),
              child: const Row(children: [
                Expanded(flex: 4, child: Text('Product', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary))),
                Expanded(flex: 1, child: Text('UOM', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary))),
                Expanded(flex: 1, child: Text('Qty', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary), textAlign: TextAlign.right)),
                Expanded(flex: 2, child: Text('Price', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary), textAlign: TextAlign.right)),
                Expanded(flex: 1, child: Text('Disc%', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary), textAlign: TextAlign.right)),
                Expanded(flex: 2, child: Text('Total', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary), textAlign: TextAlign.right)),
              ])),
            const Divider(height: 1),
            if (_items.isEmpty) const Padding(padding: EdgeInsets.symmetric(vertical: 20), child: Text('No items', style: TextStyle(color: AppTheme.textSecondary))),
            ..._items.where((i) => i['is_foc'] != true).map((it) {
              final id = it['id'] as String;
              final qty   = (it['quantity']   as num?)?.toDouble() ?? 0;
              final price = (it['unit_price'] as num?)?.toDouble() ?? 0;
              final disc  = (it['discount']   as num?)?.toDouble() ?? 0;
              final lt    = (it['line_total'] as num?)?.toDouble() ?? qty * price * (1 - disc / 100);
              if (narrow) {
                // Phone: one card per item — name on top, then qty, price,
                // discount and total on one line.
                InputDecoration dec(String l) => InputDecoration(labelText: l, isDense: true, contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6));
                return Container(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                  decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border))),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(it['products']?['name'] as String? ?? '-', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                    if (it['products']?['sku'] != null) Text(it['products']!['sku'] as String, style: const TextStyle(fontSize: 10.5, color: AppTheme.textSecondary)),
                    const SizedBox(height: 6),
                    Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
                      Text('${qty.toStringAsFixed(qty % 1 == 0 ? 0 : 2)} ${it['uoms']?['abbreviation'] ?? ''}',
                          style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12.5)),
                      const SizedBox(width: 8),
                      Expanded(flex: 3, child: _canEditPrices
                          ? TextField(controller: _priceCtrl[id], decoration: dec('Price'), textAlign: TextAlign.right, keyboardType: const TextInputType.numberWithOptions(decimal: true), onSubmitted: (_) => _saveItemPrice(id))
                          : Text('@ ${price.toStringAsFixed(2)}', textAlign: TextAlign.right, style: const TextStyle(fontSize: 12.5))),
                      const SizedBox(width: 6),
                      Expanded(flex: 2, child: _canEditPrices
                          ? TextField(controller: _discCtrl[id], decoration: dec('Disc %'), textAlign: TextAlign.right, keyboardType: const TextInputType.numberWithOptions(decimal: true), onSubmitted: (_) => _saveItemPrice(id))
                          : Text(disc > 0 ? '-${disc.toStringAsFixed(0)}%' : '', textAlign: TextAlign.right, style: const TextStyle(fontSize: 12.5))),
                      const SizedBox(width: 8),
                      Expanded(flex: 3, child: Text(money(lt), textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w700, color: AppTheme.primary))),
                    ]),
                  ]),
                );
              }
              return Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                child: Row(children: [
                  Expanded(flex: 4, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(it['products']?['name'] as String? ?? '-', style: const TextStyle(fontSize: 13)),
                    if (it['products']?['sku'] != null) Text(it['products']!['sku'] as String, style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
                  ])),
                  Expanded(flex: 1, child: Text(it['uoms']?['abbreviation'] as String? ?? '-', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
                  Expanded(flex: 1, child: Text(qty.toStringAsFixed(qty % 1 == 0 ? 0 : 2), textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w600))),
                  Expanded(flex: 2, child: _canEditPrices ? TextField(controller: _priceCtrl[id], decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 4, vertical: 4)), textAlign: TextAlign.right, keyboardType: const TextInputType.numberWithOptions(decimal: true), onSubmitted: (_) => _saveItemPrice(id)) : Text(price.toStringAsFixed(2), textAlign: TextAlign.right)),
                  Expanded(flex: 1, child: _canEditPrices ? TextField(controller: _discCtrl[id], decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 4, vertical: 4)), textAlign: TextAlign.right, keyboardType: const TextInputType.numberWithOptions(decimal: true), onSubmitted: (_) => _saveItemPrice(id)) : Text('${disc.toStringAsFixed(0)}%', textAlign: TextAlign.right)),
                  Expanded(flex: 2, child: Text(money(lt), textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w700, color: AppTheme.primary))),
                ]));
            }),
          ])),
        if (_items.any((i) => i['is_foc'] == true)) ...[
          const SizedBox(height: 16),
          Container(
            decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.teal.withOpacity(0.45))),
            child: Column(children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                decoration: BoxDecoration(color: Colors.teal.withOpacity(0.07), borderRadius: const BorderRadius.vertical(top: Radius.circular(8))),
                child: Row(children: [
                  const Icon(Icons.card_giftcard, size: 16, color: Colors.teal),
                  const SizedBox(width: 6),
                  const Text('Free of Cost Items', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: Colors.teal)),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                    decoration: BoxDecoration(color: Colors.teal.withOpacity(0.12), borderRadius: BorderRadius.circular(4)),
                    child: const Text('No invoice value · returned to stock at cost', style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: Colors.teal)),
                  ),
                ]),
              ),
              const Divider(height: 1),
              ..._items.where((i) => i['is_foc'] == true).map((it) {
                final qty = (it['quantity'] as num?)?.toDouble() ?? 0;
                return Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8), child: Row(children: [
                  Expanded(flex: 5, child: Text(it['products']?['name'] as String? ?? '-', style: const TextStyle(fontSize: 13))),
                  Expanded(flex: 2, child: Text(it['uoms']?['abbreviation'] as String? ?? '-', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
                  Expanded(flex: 2, child: Text(qty.toStringAsFixed(qty % 1 == 0 ? 0 : 2), textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w600))),
                ]));
              }),
            ]),
          ),
        ],
        const SizedBox(height: 16),
        Align(alignment: Alignment.centerRight, child: Container(padding: const EdgeInsets.all(12), width: 280,
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _tr('Subtotal', (_detail['subtotal'] as num?)?.toDouble() ?? 0),
            _tr('Discount', (_detail['discount_total'] as num?)?.toDouble() ?? 0, color: AppTheme.warning),
            const Divider(height: 8),
            _tr('Grand Total', (_detail['grand_total'] as num?)?.toDouble() ?? 0, bold: true),
          ]))),
        const SizedBox(height: 16),
        // Supervision flow (non-blocking): support documents, like GRNs.
        // Attach any time (unless voided); removing stops once supervised.
        if (_superviseFlow && _detail['id'] != null) ...[
          VoucherDocsPanel(
            voucherType: 'SRI',
            voucherId: _detail['id'] as String,
            voucherNumber: _detail['voucher_number'] as String? ?? '',
            bucket: 'si-documents',
            orgId: _orgId ?? '',
            userId: ref.read(currentUserProvider)?.id,
            canWrite: !_isVoided,
            canRemove: !_isVoided && _detail['supervised_at'] == null,
            onAudit: (action, fileName) => _logAudit(_detail['id'] as String, action, fileName),
          ),
          const SizedBox(height: 16),
        ],
        Container(
          margin: const EdgeInsets.only(bottom: 16),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Icon(Icons.notes, size: 16, color: AppTheme.textSecondary),
              const SizedBox(width: 6),
              Expanded(child: Text(_reasonRequired ? 'Reason for return *' : 'Remarks', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700))),
              // Manual Save only for the one-time reason on an issued invoice; everything else saves as you type.
              if (_canEditRemarks && !_isDraft && _isLocked)
                TextButton.icon(
                  onPressed: _remarksSaving ? null : () => _saveRemarks(),
                  icon: _remarksSaving
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.save_outlined, size: 16),
                  label: const Text('Save', style: TextStyle(fontSize: 12)),
                ),
            ]),
            const SizedBox(height: 6),
            if (_canEditRemarks && (_isDraft || !_isLocked))
              RemarksField(
                key: ValueKey('sri-remarks-${_detail['id']}'),
                orgId: _orgId ?? '',
                initial: (_detail['remarks'] as String?) ?? '',
                hint: _reasonRequired ? 'Reason for the return (required) — saved as you type; shown on the print and in the customer ledger' : 'Remarks — saved as you type; shown on the print and in the customer ledger',
                onChanged: (v) => _remarksCtrl.text = v,
                onSave: (t) async {
                  await Supabase.instance.client.from('sales_return_invoices')
                      .update({'remarks': t, 'updated_at': DateTime.now().toUtc().toIso8601String()}).eq('id', _detail['id']);
                  _detail['remarks'] = t;
                },
              )
            else if (_canEditRemarks)
              TextField(
                controller: _remarksCtrl,
                minLines: 1, maxLines: 3,
                style: const TextStyle(fontSize: 13),
                decoration: InputDecoration(
                  hintText: !_isDraft && _isLocked ? 'Reason for the return — can be entered once; locked after saving' : _reasonRequired ? 'Reason for the return (required) — shown on the print and in the customer ledger' : 'e.g. reason for the return — shown on the print and in the customer ledger',
                  isDense: true, border: const OutlineInputBorder()),
              )
            else
              Text(((_detail['remarks'] as String?) ?? '').trim().isEmpty ? '—' : (_detail['remarks'] as String).trim(),
                  style: const TextStyle(fontSize: 13)),
          ]),
        ),
        _SriAuditTrail(voucherId: _selectedId ?? ''),
      ]))),
    ]);
  }
  Widget _tr(String label, double v, {bool bold = false, Color? color}) => Padding(padding: const EdgeInsets.symmetric(vertical: 2), child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [Text(label, style: TextStyle(color: color ?? AppTheme.textSecondary, fontWeight: bold ? FontWeight.w700 : FontWeight.w500, fontSize: bold ? 14 : 12)), Text(money(v), style: TextStyle(color: color ?? (bold ? AppTheme.primary : null), fontWeight: bold ? FontWeight.w700 : FontWeight.w600, fontSize: bold ? 15 : 13))]));
}

class _SrnPickerDialog extends StatefulWidget {
  final List<Map<String, dynamic>> srns;
  const _SrnPickerDialog({required this.srns});
  @override State<_SrnPickerDialog> createState() => _SrnPickerDialogState();
}
class _SrnPickerDialogState extends State<_SrnPickerDialog> {
  String _q = '';
  @override Widget build(BuildContext context) {
    final q = _q.toLowerCase();
    final filtered = widget.srns.where((s) => matchesQuery('${s['voucher_number'] ?? ''} ${s['customers']?['shop_name'] ?? ''}', q)).toList();
    return AlertDialog(
      title: Text('Pick a confirmed SRN  ·  ${widget.srns.length} eligible'),
      content: SizedBox(width: 520, height: 440, child: Column(children: [
        TextField(decoration: const InputDecoration(hintText: 'Search SRN # / customer', prefixIcon: Icon(Icons.search, size: 18), isDense: true), onChanged: (v) => setState(() => _q = v), autofocus: true),
        const SizedBox(height: 12),
        Expanded(child: filtered.isEmpty ? const Center(child: Text('No eligible SRNs.', style: TextStyle(color: AppTheme.textSecondary)))
          : ListView.separated(itemCount: filtered.length, separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (_, i) { final s = filtered[i]; return ListTile(dense: true,
                title: Text(s['voucher_number'] as String? ?? '-', style: const TextStyle(fontWeight: FontWeight.w700)),
                subtitle: Text(s['customers']?['shop_name'] as String? ?? 'Walk-in', style: const TextStyle(fontSize: 11)),
                onTap: () => Navigator.pop(context, s)); })),
      ])),
      actions: [TextButton(onPressed: () => Navigator.pop(context, null), child: const Text('Cancel'))],
    );
  }
}

class _SriInfoStrip extends StatelessWidget {
  final String? address, contact, phone, salesperson, preparedBy;
  const _SriInfoStrip({this.address, this.contact, this.phone, this.salesperson, this.preparedBy});
  @override Widget build(BuildContext context) {
    final tiles = <Widget>[
      if (address != null && address!.trim().isNotEmpty) _t(Icons.location_on_outlined, 'Address', address!),
      if (contact != null && contact!.isNotEmpty) _t(Icons.account_circle_outlined, 'Contact', contact!),
      if (phone != null && phone!.isNotEmpty) _t(Icons.phone_outlined, 'Phone', phone!),
      if (salesperson != null && salesperson!.isNotEmpty) _t(Icons.person_pin_outlined, 'Salesperson', salesperson!),
    ];
    if (tiles.isEmpty && (preparedBy == null || preparedBy!.isEmpty)) return const SizedBox.shrink();
    return Container(margin: const EdgeInsets.only(top: 8), padding: const EdgeInsets.all(12), decoration: BoxDecoration(color: AppTheme.background, border: Border.all(color: AppTheme.border), borderRadius: BorderRadius.circular(8)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (tiles.isNotEmpty) Wrap(spacing: 24, runSpacing: 8, children: tiles),
        if (preparedBy != null && preparedBy!.isNotEmpty) ...[if (tiles.isNotEmpty) const SizedBox(height: 8), Row(children: [const Icon(Icons.draw_outlined, size: 14, color: AppTheme.textSecondary), const SizedBox(width: 6), Text('Prepared by: $preparedBy', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary, fontStyle: FontStyle.italic))])],
      ]));
  }
  Widget _t(IconData icon, String label, String val) => ConstrainedBox(constraints: const BoxConstraints(maxWidth: 300), child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [Icon(icon, size: 16, color: AppTheme.textSecondary), const SizedBox(width: 6), Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [Text(label, style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary)), Text(val, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500))])]));
}

class _SriChip extends StatelessWidget { final String label, value; const _SriChip({required this.label, required this.value}); @override Widget build(BuildContext context) => Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(6), border: Border.all(color: AppTheme.border)), child: Row(mainAxisSize: MainAxisSize.min, children: [Text('$label: ', style: const TextStyle(color: AppTheme.textSecondary, fontSize: 11)), Text(value, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12))])); }
class _SriTab extends StatelessWidget { final String label, value, current; final ValueChanged<String> onTap; const _SriTab({required this.label, required this.value, required this.current, required this.onTap}); @override Widget build(BuildContext context) { final active = value == current; return GestureDetector(onTap: () => onTap(value), child: Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4), decoration: BoxDecoration(color: active ? AppTheme.primary : AppTheme.background, borderRadius: BorderRadius.circular(12), border: Border.all(color: active ? AppTheme.primary : AppTheme.border)), child: Text(label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: active ? Colors.white : AppTheme.textSecondary)))); } }

class _SriAuditTrail extends StatelessWidget {
  final String voucherId; const _SriAuditTrail({required this.voucherId});
  @override Widget build(BuildContext context) {
    if (voucherId.isEmpty) return const SizedBox.shrink();
    return FutureBuilder<List<dynamic>>(
      future: Supabase.instance.client.from('voucher_audit_log').select('*, users(name)').eq('voucher_id', voucherId).eq('voucher_type', 'SRI').order('created_at', ascending: false).limit(20),
      builder: (ctx, snap) {
        if (!snap.hasData || (snap.data as List).isEmpty) return Container(margin: const EdgeInsets.only(top: 4), padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)), child: const Row(children: [Icon(Icons.history, size: 14, color: AppTheme.textSecondary), SizedBox(width: 8), Text('No activity logged yet', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))]));
        final entries = List<Map<String, dynamic>>.from(snap.data!);
        return Container(margin: const EdgeInsets.only(top: 4), padding: const EdgeInsets.all(12), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Audit Trail', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary, letterSpacing: 0.6)), const SizedBox(height: 8),
            ...entries.map((e) { final a = e['action'] as String? ?? '-'; final ts = e['created_at'] != null ? DateFormat(orgTime('d MMM HH:mm')).format(DateTime.parse(e['created_at'] as String).toLocal()) : ''; final d = e['details'] as String? ?? ''; Color color; switch (a) { case 'created': color = AppTheme.primary; break; case 'issued': color = AppTheme.success; break; case 'deleted': color = AppTheme.danger; break; case 'locked': color = Colors.orange; break; default: color = AppTheme.textSecondary; } return Padding(padding: const EdgeInsets.symmetric(vertical: 3), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [Icon(Icons.history, size: 13, color: color), const SizedBox(width: 8), Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Row(children: [Text(a, style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12, color: color)), const Spacer(), Text(ts, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary))]), if (d.isNotEmpty) Text(d, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary))]))])); }),
          ]));
      });
  }
}
