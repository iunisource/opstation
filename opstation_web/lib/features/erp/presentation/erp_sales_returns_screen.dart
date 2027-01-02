import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:intl/intl.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/search/text_search.dart';
import '../../../core/layout/main_layout.dart';
import '../../../core/layout/collapsible_list_pane.dart';
import '../../auth/auth_controller.dart';
import '../services/voucher_pdf.dart';
import '../services/voucher_meta.dart';
import '../../../core/widgets/product_picker.dart';
import '../../../core/utils/friendly_error.dart';
import 'package:opstation_web/core/widgets/branch_empty_hint.dart';
import 'package:opstation_web/core/widgets/voucher_sort.dart';
import '../../../core/format/time_format.dart';
import '../services/voucher_prefix.dart';
import '../../../core/widgets/voucher_filter_pill.dart';
import '../widgets/remarks_field.dart';

/// Sales Return Note (SRN) — Intent only, like SO.
/// Items: Product | UOM | Qty ONLY. No prices, no stock movement.
/// Stock moves when the Sales Return Invoice (SRI) is issued.
class ErpSalesReturnsScreen extends ConsumerStatefulWidget {
  const ErpSalesReturnsScreen({super.key});
  @override ConsumerState<ErpSalesReturnsScreen> createState() => _ErpSalesReturnsScreenState();
}

class _ErpSalesReturnsScreenState extends ConsumerState<ErpSalesReturnsScreen> {
  List<Map<String, dynamic>> _returns = [];
  List<Map<String, dynamic>> _products = [];
  List<Map<String, dynamic>> _uoms = [];
  List<Map<String, dynamic>> _customers = [];
  String? _selectedId;
  Map<String, dynamic> _detail = {};
  List<Map<String, dynamic>> _items = [];
  VoucherMeta _meta = VoucherMeta();
  bool _listLoading = true;
  bool _detailLoading = false;
  bool _datesEditable = false;
  bool _generating = false; // re-entrancy guard for SRI generation (block double-click)
  String _search = '';
  String? _addProductId;
  String? _addUomId;
  int _addRowKey = 0;
  final _addQtyCtrl = TextEditingController(text: '1');
  final _addQtyFocus = FocusNode();
  // Free-of-cost (FOC) lines: goods the customer returns that were given free. They go back to
  // stock at cost (like the outgoing FOC left at cost) and carry no invoice value.
  String? _focProductId;
  String? _focUomId;
  final _focQtyCtrl = TextEditingController(text: '1');
  final _focQtyFocus = FocusNode();
  String _statusFilter = 'all';
  bool _focEnabled = false; // org.foc_enabled — the same toggle as the Sales Order

  // ── Remarks ────────────────────────────────────────────────────────────────
  // Free text about this Sales Return Note; printed on the note. Editable on a draft; admins can
  // still correct it after it is saved (not on a voided note).
  final _remarksCtrl = TextEditingController();
  bool _remarksSaving = false;
  bool get _canEditRemarks => !_isVoided && (_isDraft || _isAdmin);

  Future<void> _saveRemarks({bool quiet = false}) async {
    final id = _detail['id'] as String?;
    if (id == null) return;
    final v = _remarksCtrl.text.trim();
    if (v == ((_detail['remarks'] as String?) ?? '').trim()) return;
    setState(() => _remarksSaving = true);
    try {
      await Supabase.instance.client.from('sales_returns').update({'remarks': v.isEmpty ? null : v}).eq('id', id);
      _detail['remarks'] = v.isEmpty ? null : v;
      await _logAudit(id, 'edited', v.isEmpty ? 'Remarks cleared' : 'Remarks: $v');
      if (!quiet) _showSnack('Remarks saved');
    } catch (e) {
      _showSnack(friendlyError('Remarks did not save', e));
    }
    if (mounted) setState(() => _remarksSaving = false);
  }

  /// The remarks to print: what is typed, else what is saved.
  String? get _remarksForPrint {
    final r = _remarksCtrl.text.trim().isNotEmpty ? _remarksCtrl.text.trim() : ((_detail['remarks'] as String?) ?? '').trim();
    return r.isEmpty ? null : r;
  }

  /// Autosaved remark: the note, and any return invoice made from it that is still open.
  Future<void> _autoSaveRemarks(String? text) async {
    final id = _detail['id'] as String?;
    if (id == null) return;
    final db = Supabase.instance.client;
    await db.from('sales_returns').update({'remarks': text}).eq('id', id);
    _detail['remarks'] = text;
    try { await db.from('sales_return_invoices').update({'remarks': text}).eq('srn_id', id).eq('is_locked', false); } catch (_) {}
  }

  Widget _remarksCard() {
    final shown = ((_detail['remarks'] as String?) ?? '').trim();
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Remarks', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        if (_canEditRemarks)
          RemarksField(
            key: ValueKey('srn-remarks-${_detail['id']}'),
            orgId: _orgId ?? '',
            initial: (_detail['remarks'] as String?) ?? '',
            hint: 'Remarks (saved as you type, copied to the return invoice)',
            onChanged: (v) => _remarksCtrl.text = v,
            onSave: _autoSaveRemarks,
          )
        else
          Text(shown.isEmpty ? '—' : shown, style: const TextStyle(fontSize: 13)),
      ]),
    );
  }

  @override void initState() { super.initState(); _loadList(); _loadLookups(); }
  @override void dispose() { _addQtyCtrl.dispose(); _addQtyFocus.dispose(); _focQtyCtrl.dispose(); _focQtyFocus.dispose(); _remarksCtrl.dispose(); super.dispose(); }

  String? get _orgId => ref.read(currentUserProvider)?.orgId;
  String? get _branchId => ref.read(selectedBranchProvider)?['id'] as String?;
  bool get _isLocked => _detail['is_locked'] as bool? ?? false;
  bool get _isVoided => _detail['is_voided'] as bool? ?? false;
  bool get _isDraft  => !_isLocked;
  // Sales Return Invoices made from this SRN (not voided). While one exists the
  // SRN's customer is fixed, the same way an SO's customer is fixed once a
  // Delivery Order exists against it.
  bool _hasSri = false;
  List<String> _sriRefs = [];
  /// The customer can be changed while the SRN is unlocked and no Sales Return
  /// Invoice has been made from it.
  bool get _canEditParty => !_isVoided && !_isLocked && !_hasSri;
  bool get _canDelete { final r = ref.read(currentUserProvider)?.role; return r == WebUserRole.masterAdmin || r == WebUserRole.admin; }
  bool get _canUnlock { final r = ref.read(currentUserProvider)?.role; return r == WebUserRole.masterAdmin || r == WebUserRole.admin; }
  bool get _isAdmin { final r = ref.read(currentUserProvider)?.role; return r == WebUserRole.masterAdmin || r == WebUserRole.admin; }
  // Date is editable when the admin toggle (org.srn_date_editable) is on, or the
  // user is an admin — and only while the note is still an open, un-voided draft.
  bool get _canEditDate => (_datesEditable || _isAdmin) && !_isLocked && !_isVoided;

  void _showSnack(String m) { if (!mounted) return; ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating)); }

  Future<void> _loadLookups() async {
    final orgId = _orgId; if (orgId == null) return;
    final client = Supabase.instance.client;
    final results = await Future.wait([
      client.from('products').select('id,name,sku,base_uom_id,selling_price,product_main_group').eq('org_id', orgId).eq('is_active', true).order('name').limit(10000),
      client.from('uoms').select().eq('org_id', orgId).order('name'),
    ]);
    if (mounted) setState(() { _products = List<Map<String, dynamic>>.from(results[0]); _uoms = List<Map<String, dynamic>>.from(results[1]); });
    try {
      final cfg = await client.from('app_config').select('value').eq('org_id', orgId).eq('key', 'org.srn_date_editable').maybeSingle();
      if (mounted) setState(() => _datesEditable = (cfg?['value'] as String?) == 'true');
    } catch (_) {}
    try {
      final rows = await client.from('app_config').select('value').eq('org_id', orgId).eq('key', 'org.foc_enabled');
      if (mounted) setState(() => _focEnabled = (rows as List).any((r) => (r['value'] as String?) == 'true'));
    } catch (_) {}
    _ensureCustomers();
  }

  Future<void> _pickDate() async {
    final cur = _detail['voucher_date'] != null ? DateTime.tryParse(_detail['voucher_date'] as String) : null;
    final picked = await showDatePicker(context: context, initialDate: cur ?? DateTime.now(),
        firstDate: DateTime(2020), lastDate: DateTime(2100));
    if (picked == null) return;
    final iso = DateFormat('yyyy-MM-dd').format(picked);
    try {
      await Supabase.instance.client.from('sales_returns')
          .update({'voucher_date': iso, 'updated_at': DateTime.now().toUtc().toIso8601String()}).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'date_changed', 'Voucher date set to $iso');
      if (mounted) setState(() { _detail['voucher_date'] = iso; final i = _returns.indexWhere((r) => r['id'] == _detail['id']); if (i >= 0) _returns[i]['voucher_date'] = iso; });
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void>? _customersFuture;
  bool _customersLoading = false;
  // Returns immediately if already loaded; otherwise awaits the single in-flight
  // load (so opening the picker early waits instead of showing an empty list).
  Future<void> _ensureCustomers() {
    if (_customers.isNotEmpty) return Future.value();
    return _customersFuture ??= _loadCustomersNow();
  }
  Future<void> _loadCustomersNow() async {
    final orgId = _orgId; if (orgId == null) return;
    if (mounted) setState(() => _customersLoading = true);
    try {
      final client = Supabase.instance.client;
      final List<Map<String, dynamic>> c = [];
      var off = 0;
      while (true) {
        final p = await client.from('customers').select('id,shop_name,code').eq('org_id', orgId).eq('is_active', true).order('shop_name').range(off, off + 999);
        c.addAll(List<Map<String, dynamic>>.from(p));
        if (p.length < 1000) break;
        off += 1000;
      }
      if (mounted) setState(() { _customers = c; });
    } catch (_) {}
    _customersFuture = null;
    if (mounted) setState(() => _customersLoading = false);
  }

  Future<void> _loadList() async {
    final orgId = _orgId; final branchId = _branchId; if (orgId == null) return;
    setState(() => _listLoading = true);
    try {
      var q = Supabase.instance.client.from('sales_returns')
          .select('id,voucher_number,voucher_date,status,is_locked,is_voided,customer_id,customers(shop_name)')
          .eq('org_id', orgId);
      if (branchId != null) q = q.eq('branch_id', branchId);
      final r = await q.order('voucher_date', ascending: false).order('voucher_number', ascending: false).limit(2000);
      setState(() { _returns = List<Map<String, dynamic>>.from(r); _listLoading = false; });
    } catch (e) { _showSnack(friendlyError('Could not load', e)); setState(() => _listLoading = false); }
  }

  Future<void> _loadDetail(String id) async {
    setState(() { _detailLoading = true; _selectedId = id; });
    try {
      final client = Supabase.instance.client;
      final ret = await client.from('sales_returns')
          .select('*,customers(shop_name,code,address,contact_person,phone),branches(name)')
          .eq('id', id).single();
      final items = await client.from('sales_return_items')
          .select('*,products(name,sku),uoms(abbreviation)').eq('return_id', id);
      final meta = await VoucherMeta.fetch(orgId: _orgId ?? '', customerId: ret['customer_id'] as String?, createdById: ret['created_by'] as String?);
      final sris = await _activeSris(id);
      setState(() {
        _detail = Map<String, dynamic>.from(ret); _remarksCtrl.text = (ret['remarks'] as String?) ?? ''; _items = List<Map<String, dynamic>>.from(items); _meta = meta;
        _hasSri = sris.isNotEmpty;
        _sriRefs = [for (final x in sris) (x['voucher_number'] as String? ?? '').trim()].where((v) => v.isNotEmpty).toList();
        _detailLoading = false;
      });
    } catch (e) { _showSnack(friendlyError('Could not open this', e)); setState(() => _detailLoading = false); }
  }

  /// Sales Return Invoices made from this SRN that are not voided.
  Future<List<Map<String, dynamic>>> _activeSris(String srnId) async {
    final r = await Supabase.instance.client.from('sales_return_invoices')
        .select('id,voucher_number,is_voided').eq('srn_id', srnId);
    return List<Map<String, dynamic>>.from(r).where((x) => x['is_voided'] != true).toList();
  }

  /// Change the SRN's customer — allowed while it is unlocked and no Sales
  /// Return Invoice has been made from it (re-checked on the server first).
  /// Move an open (unlocked, un-voided) SRN to another branch. The voucher number stays the same;
  /// the note leaves this branch's list, so the screen reloads and shows nothing selected.
  bool get _canEditBranch => !_isVoided && !_isLocked && !_hasSri;

  Future<void> _changeBranch() async {
    final branches = ref.read(userBranchesProvider).valueOrNull ?? [];
    final curId = _detail['branch_id'] as String?;
    final others = branches.where((b) => b['id'] != curId).toList();
    if (others.isEmpty) { _showSnack('You have no other branch to move this note to.'); return; }
    String? pick;
    final ok = await showDialog<bool>(context: context, builder: (ctx) => StatefulBuilder(builder: (ctx, setD) => AlertDialog(
      title: const Text('Change branch'),
      content: SizedBox(width: 340, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('${_detail['voucher_number'] ?? ''} is now in ${_detail['branches']?['name'] ?? 'this branch'}. The voucher number stays the same.',
            style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
        const SizedBox(height: 12),
        for (final b in others)
          RadioListTile<String>(dense: true, contentPadding: EdgeInsets.zero, title: Text('${b['name']}'),
              value: b['id'] as String, groupValue: pick, onChanged: (v) => setD(() => pick = v)),
      ])),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        ElevatedButton(onPressed: pick == null ? null : () => Navigator.pop(ctx, true), child: const Text('Move')),
      ],
    )));
    if (ok != true || pick == null) return;
    final target = others.firstWhere((b) => b['id'] == pick);
    final id = _detail['id'] as String;
    try {
      final fresh = await Supabase.instance.client.from('sales_returns').select('is_locked,is_voided').eq('id', id).maybeSingle();
      if (fresh == null || fresh['is_locked'] == true || fresh['is_voided'] == true) { _showSnack('This note was locked or voided meanwhile, so the branch cannot change.'); return; }
      await Supabase.instance.client.from('sales_returns')
          .update({'branch_id': pick, 'updated_at': DateTime.now().toUtc().toIso8601String()}).eq('id', id);
      await _logAudit(id, 'branch_changed', 'Branch changed from ${_detail['branches']?['name'] ?? '-'} to ${target['name']}');
      if (!mounted) return;
      setState(() { _selectedId = null; _detail = {}; _items = []; });
      _showSnack('Moved to ${target['name']}. Switch the branch at the top to see it there.');
      _loadList();
    } catch (e) { _showSnack(friendlyError('Could not change the branch', e)); }
  }

  Future<void> _changeCustomer() async {
    final id = _detail['id'] as String?;
    if (id == null || !_canEditParty) return;
    if (_customers.isEmpty) { _showSnack('Loading customers…'); await _ensureCustomers(); }
    if (!mounted) return;
    final picked = await showDialog<Map<String, dynamic>?>(context: context, builder: (_) => _CustomerPickDialog(customers: _customers));
    if (picked == null || picked['id'] == _detail['customer_id']) return;
    try {
      final client = Supabase.instance.client;
      final fresh = await client.from('sales_returns').select('is_locked,is_voided').eq('id', id).maybeSingle();
      if (fresh == null || fresh['is_voided'] == true) { _showSnack('This SRN was voided.'); _loadDetail(id); return; }
      if (fresh['is_locked'] == true) { _showSnack('This SRN was locked meanwhile. Unlock it to change the customer.'); _loadDetail(id); return; }
      final sris = await _activeSris(id);
      if (sris.isNotEmpty) {
        final refs = [for (final x in sris) (x['voucher_number'] as String? ?? '')].where((v) => v.isNotEmpty).join(', ');
        _showSnack('Sales Return Invoice ${refs.isEmpty ? '' : '$refs '}exists against this SRN. Void it first to change the customer.');
        _loadDetail(id);
        return;
      }
      await client.from('sales_returns').update({
        'customer_id': picked['id'], 'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', id);
      await _logAudit(id, 'customer_changed', 'Customer set to ${picked['shop_name'] ?? '-'}');
      _showSnack('Customer changed to ${picked['shop_name'] ?? '-'}');
      await _loadList();
      _loadDetail(id);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _logAudit(String id, String action, String? details) async {
    try {
      await Supabase.instance.client.from('voucher_audit_log').insert({
        'org_id': _orgId, 'voucher_id': id, 'voucher_type': 'SRN',
        'action': action, 'details': details, 'performed_by': ref.read(currentUserProvider)?.id,
      });
    } catch (_) {}
  }

  Future<void> _createNew() async {
    final orgId = _orgId; final branchId = _branchId;
    if (orgId == null || branchId == null) { _showSnack('Select a branch first'); return; }
    if (_customers.isEmpty) { _showSnack('Loading customers…'); await _ensureCustomers(); }
    final picked = await showDialog<Map<String, dynamic>?>(context: context, builder: (_) => _CustomerPickDialog(customers: _customers));
    if (picked == null) return;
    setState(() => _detailLoading = true);
    try {
      final year = DateTime.now().year;
      final nextNum = await Supabase.instance.client.rpc('next_voucher_number', params: {'p_org_id': orgId, 'p_branch_id': branchId, 'p_type': 'SRN', 'p_year': year});
      final vNum = '${await VoucherPrefix.of(orgId)}SRN-$year-${nextNum.toString().padLeft(4, '0')}';
      final retId = 'sr_${DateTime.now().millisecondsSinceEpoch}';
      await Supabase.instance.client.from('sales_returns').insert({
        'id': retId, 'org_id': orgId, 'branch_id': branchId,
        'voucher_number': vNum, 'voucher_date': DateFormat('yyyy-MM-dd').format(DateTime.now()),
        'customer_id': picked['id'], 'subtotal': 0, 'discount_total': 0, 'grand_total': 0,
        'status': 'draft', 'is_locked': false, 'created_by': ref.read(currentUserProvider)?.id,
      });
      await _logAudit(retId, 'created', '$vNum created');
      _showSnack('$vNum created — add items, then confirm');
      await _loadList(); _loadDetail(retId);
    } catch (e) { setState(() => _detailLoading = false); _showSnack(friendlyError('That did not save', e)); }
  }

  // Same full-screen searchable picker used on PO / SO (core/widgets/product_picker.dart).
  Future<void> _pickAddProduct() async {
    final p = await pickProduct(context, _products, title: 'Add product');
    if (p == null || p.isEmpty) return;
    setState(() {
      _addProductId = p['id'] as String?;
      _addUomId = p['base_uom_id'] as String?;
      _addQtyCtrl.text = '1';
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _addQtyCtrl.selection = TextSelection(baseOffset: 0, extentOffset: _addQtyCtrl.text.length);
      _addQtyFocus.requestFocus();
    });
  }

  // Enter on Qty: add the line, then reopen the picker for the next product.
  Future<void> _addItemAndPickNext() async {
    final before = _items.length;
    await _addItem();
    if (!mounted || _items.length == before) return; // add failed / duplicate — keep focus
    await Future.delayed(const Duration(milliseconds: 50));
    if (!mounted) return;
    await _pickAddProduct();
  }

  Future<void> _addItem() async {
    if (_addProductId == null || _addUomId == null) { _showSnack('Select product and UOM'); return; }
    if (_items.any((i) => i['product_id'] == _addProductId && i['is_foc'] != true)) { _showSnack('Already added'); return; }
    final qty = double.tryParse(_addQtyCtrl.text.trim()) ?? 0;
    if (qty <= 0) { _showSnack('Qty must be > 0'); return; }
    final prod = _products.firstWhere((p) => p['id'] == _addProductId, orElse: () => {});
    final uom  = _uoms.firstWhere((u) => u['id'] == _addUomId, orElse: () => {});
    final itemId = 'sri_${DateTime.now().microsecondsSinceEpoch}';
    try {
      await Supabase.instance.client.from('sales_return_items').insert({
        'id': itemId, 'return_id': _detail['id'],
        'product_id': _addProductId, 'uom_id': _addUomId,
        'quantity': qty, 'unit_price': 0, 'discount': 0, 'line_total': 0,
      });
      setState(() {
        _items.add({'id': itemId, 'return_id': _detail['id'],
          'product_id': _addProductId, 'uom_id': _addUomId, 'quantity': qty,
          'unit_price': 0, 'discount': 0, 'line_total': 0,
          'products': {'name': prod['name'], 'sku': prod['sku']}, 'uoms': {'abbreviation': uom['abbreviation']}});
        _addProductId = null; _addUomId = null; _addQtyCtrl.text = '1'; _addRowKey++;
      });
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  // ── Free-of-cost lines ────────────────────────────────────────────────────
  Future<bool> _pickFocProduct() async {
    final p = await pickProduct(context, _products, title: 'Add free product');
    if (p == null || p.isEmpty) return false;
    setState(() {
      _focProductId = p['id'] as String?;
      _focUomId = p['base_uom_id'] as String?;
      _focQtyCtrl.text = '1';
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _focQtyCtrl.selection = TextSelection(baseOffset: 0, extentOffset: _focQtyCtrl.text.length);
      _focQtyFocus.requestFocus();
    });
    return true;
  }

  Future<void> _addFocItemAndPickNext() async {
    final before = _items.length;
    await _addFocItem();
    if (!mounted || _items.length <= before) return;
    await Future.delayed(const Duration(milliseconds: 50));
    if (!mounted) return;
    await _pickFocProduct();
  }

  Future<void> _addFocItem() async {
    if (_focProductId == null || _focUomId == null) { _showSnack('Select product and UOM'); return; }
    if (_items.any((i) => i['product_id'] == _focProductId && i['is_foc'] == true)) { _showSnack('Already added to the free items'); return; }
    final qty = double.tryParse(_focQtyCtrl.text.trim()) ?? 0;
    if (qty <= 0) { _showSnack('Qty must be > 0'); return; }
    final prod = _products.firstWhere((p) => p['id'] == _focProductId, orElse: () => {});
    final uom  = _uoms.firstWhere((u) => u['id'] == _focUomId, orElse: () => {});
    final itemId = 'sri_${DateTime.now().microsecondsSinceEpoch}';
    try {
      await Supabase.instance.client.from('sales_return_items').insert({
        'id': itemId, 'return_id': _detail['id'],
        'product_id': _focProductId, 'uom_id': _focUomId,
        'quantity': qty, 'unit_price': 0, 'discount': 0, 'line_total': 0,
        'is_foc': true,
      });
      setState(() {
        _items.add({'id': itemId, 'return_id': _detail['id'],
          'product_id': _focProductId, 'uom_id': _focUomId, 'quantity': qty,
          'unit_price': 0, 'discount': 0, 'line_total': 0, 'is_foc': true,
          'products': {'name': prod['name'], 'sku': prod['sku']}, 'uoms': {'abbreviation': uom['abbreviation']}});
        _focProductId = null; _focUomId = null; _focQtyCtrl.text = '1';
      });
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Widget _focSection(bool narrow) {
    final foc = _items.where((i) => i['is_foc'] == true).toList();
    if (foc.isEmpty && !(_isDraft && _focEnabled)) return const SizedBox.shrink();
    final hp = EdgeInsets.symmetric(horizontal: narrow ? 10 : 16, vertical: 8);
    return Padding(padding: const EdgeInsets.only(top: 16), child: Container(
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.teal.withOpacity(0.45))),
      child: Column(children: [
        Container(
          padding: EdgeInsets.symmetric(horizontal: narrow ? 10 : 16, vertical: 10),
          decoration: BoxDecoration(color: Colors.teal.withOpacity(0.07), borderRadius: const BorderRadius.vertical(top: Radius.circular(8))),
          child: Row(children: [
            const Icon(Icons.card_giftcard, size: 16, color: Colors.teal),
            const SizedBox(width: 6),
            const Text('Free of Cost Items', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: Colors.teal)),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(color: Colors.teal.withOpacity(0.12), borderRadius: BorderRadius.circular(4)),
              child: const Text('No invoice value', style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: Colors.teal)),
            ),
          ]),
        ),
        const Divider(height: 1),
        if (foc.isEmpty) const Padding(padding: EdgeInsets.symmetric(vertical: 14), child: Text('No free items — add below', style: TextStyle(color: AppTheme.textSecondary, fontSize: 12))),
        ...foc.map((it) {
          final qty = (it['quantity'] as num?)?.toDouble() ?? 0;
          return Padding(padding: hp, child: Row(children: [
            Expanded(flex: 5, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(it['products']?['name'] as String? ?? '-', style: const TextStyle(fontSize: 13)),
              if (it['products']?['sku'] != null) Text(it['products']!['sku'] as String, style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
            ])),
            Expanded(flex: 2, child: Text(it['uoms']?['abbreviation'] as String? ?? '-', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
            Expanded(flex: 2, child: Text(qty.toStringAsFixed(qty % 1 == 0 ? 0 : 2), textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w600))),
            SizedBox(width: 44, child: _isDraft ? IconButton(icon: const Icon(Icons.delete_outline, size: 18, color: AppTheme.danger), onPressed: () => _deleteItem(it['id'] as String)) : null),
          ]));
        }),
        if (_isDraft && _focEnabled) ...[
          const Divider(height: 1),
          Container(padding: hp,
            child: Flex(direction: narrow ? Axis.vertical : Axis.horizontal, crossAxisAlignment: narrow ? CrossAxisAlignment.stretch : CrossAxisAlignment.center, children: [
              _flexOrFull(narrow, 5, Builder(builder: (ctx) {
                final sel = _focProductId == null ? null : _products.firstWhere((x) => x['id'] == _focProductId, orElse: () => <String, dynamic>{});
                final name = (sel == null || sel.isEmpty) ? null : sel['name'] as String?;
                return InkWell(
                  onTap: _pickFocProduct,
                  child: InputDecorator(
                    decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 10), border: OutlineInputBorder()),
                    child: Row(children: [
                      Expanded(child: Text(name ?? '+ Add free product', maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12.5, color: name == null ? AppTheme.primary : Colors.black87))),
                      const Icon(Icons.arrow_drop_down, size: 20, color: AppTheme.textSecondary),
                    ]),
                  ),
                );
              })),
              if (narrow) const SizedBox(height: 8),
              _addControls(narrow, [
                Expanded(flex: 2, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: DropdownButtonFormField<String>(value: _focUomId, isDense: true, isExpanded: true,
                    decoration: const InputDecoration(hintText: 'UOM', isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 6, vertical: 6)),
                    items: _uoms.map((u) => DropdownMenuItem<String>(value: u['id'] as String, child: Text(u['abbreviation'] as String? ?? '', style: const TextStyle(fontSize: 12)))).toList(),
                    onChanged: (v) => setState(() => _focUomId = v)))),
                Expanded(flex: 2, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: TextField(controller: _focQtyCtrl, focusNode: _focQtyFocus, decoration: const InputDecoration(hintText: 'Qty', isDense: true), textAlign: TextAlign.right,
                      keyboardType: const TextInputType.numberWithOptions(decimal: true), textInputAction: TextInputAction.done, onSubmitted: (_) => _addFocItemAndPickNext()))),
                SizedBox(width: 44, child: IconButton(icon: const Icon(Icons.add_circle, color: AppTheme.primary), tooltip: 'Add free item', onPressed: _addFocItem)),
              ]),
            ])),
        ],
      ]),
    ));
  }

  Future<void> _deleteItem(String itemId) async {
    try {
      await Supabase.instance.client.from('sales_return_items').delete().eq('id', itemId);
      setState(() => _items.removeWhere((i) => i['id'] == itemId));
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  // Stock posting now lives in atomic DB functions (confirm_sales_return /
  // reverse_sales_return / void_sales_return) — one transaction each,
  // status-guarded so retries and double-clicks cannot double-post.

  Future<void> _confirmReturn() async {
    if (_items.isEmpty) { _showSnack('Add at least one item before confirming'); return; }
    await _saveRemarks(quiet: true); // typed remarks are kept with the note
    // Check if SRI already exists
    try {
      // Only a live (not voided) invoice blocks re-confirming. A voided SRI
      // was reversed, so the SRN can be confirmed and invoiced again.
      final existing = await _activeSris(_detail['id'] as String);
      if (existing.isNotEmpty) { _showSnack('Invoice ${existing.first['voucher_number']} already exists. Void it first to re-confirm.'); return; }
    } catch (_) {}
    try {
      // Atomic + idempotent: the DB function claims the draft (lock guard),
      // posts stock IN + movements and the audit row in ONE transaction.
      // The financial side is posted later by the Return Invoice.
      await Supabase.instance.client.rpc('confirm_sales_return', params: {
        'p_id': _detail['id'],
        'p_user_id': ref.read(currentUserProvider)?.id,
      });
      _showSnack('Confirmed — stock returned to inventory; ready to generate the Sales Return Invoice');
      _loadDetail(_detail['id'] as String); _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _generateInvoice() async {
    // The invoice belongs to the SRN's own branch (it can differ from the top selector after a branch change).
    final orgId = _orgId; final branchId = (_detail['branch_id'] as String?) ?? _branchId;
    if (orgId == null || branchId == null) return;
    if (_items.isEmpty) { _showSnack('No items to invoice'); return; }
    try {
      final existing = await _activeSris(_detail['id'] as String);
      if (existing.isNotEmpty) { _showSnack('Invoice ${existing.first['voucher_number']} already exists'); return; }
    } catch (_) {}
    final confirm = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Generate Sales Return Invoice?'),
      content: const Text('A draft SRI will be created with the product sale prices. Review prices, then issue it to post the return to the ledger.'),
      actions: [TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Generate'))],
    ));
    if (confirm != true) return;
    if (_generating) return; // block a rapid second click before the first finishes
    setState(() => _generating = true);
    final srnId = _detail['id'] as String;
    final userId = ref.read(currentUserProvider)?.id;
    try {
      // Re-check inside the guarded section: if an SRI was created between the
      // first check and now, stop (the DB unique index is the final backstop).
      final dupe = await Supabase.instance.client.from('sales_return_invoices')
          .select('voucher_number').eq('srn_id', srnId).eq('is_voided', false);
      if ((dupe as List).isNotEmpty) { _showSnack('Invoice ${dupe.first['voucher_number']} already exists'); return; }
      final year = DateTime.now().year;
      final nextNum = await Supabase.instance.client.rpc('next_voucher_number', params: {'p_org_id': orgId, 'p_branch_id': branchId, 'p_type': 'SRI', 'p_year': year});
      final vNum = '${await VoucherPrefix.of(orgId)}SRI-$year-${nextNum.toString().padLeft(4, '0')}';
      final invId = 'sri_${DateTime.now().millisecondsSinceEpoch}';
      await Supabase.instance.client.from('sales_return_invoices').insert({
        'id': invId, 'org_id': orgId, 'branch_id': branchId,
        'voucher_number': vNum, 'voucher_date': DateFormat('yyyy-MM-dd').format(DateTime.now()),
        'srn_id': srnId, 'customer_id': _detail['customer_id'],
        'subtotal': 0, 'discount_total': 0, 'grand_total': 0,
        'remarks': ((_detail['remarks'] as String?) ?? '').trim().isEmpty ? null : (_detail['remarks'] as String).trim(),
        'status': 'draft', 'is_locked': false, 'created_by': userId,
      });
      // Read the SRN lines fresh from the database (not the on-screen list) and
      // insert them all in ONE call: every line lands on the SRI or none does.
      final srnLines = List<Map<String, dynamic>>.from(await Supabase.instance.client
          .from('sales_return_items').select('*').eq('return_id', srnId));
      final pids = [for (final si in srnLines) si['product_id'] as String];
      final prods = pids.isEmpty ? <Map<String, dynamic>>[] : List<Map<String, dynamic>>.from(
          await Supabase.instance.client.from('products').select('id,selling_price').inFilter('id', pids));
      final priceMap = {for (final p in prods) p['id'] as String: (p['selling_price'] as num?)?.toDouble() ?? 0};
      final stamp = DateTime.now().microsecondsSinceEpoch;
      var n = 0;
      final lines = <Map<String, dynamic>>[
        for (final si in srnLines)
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
        try { await Supabase.instance.client.from('sales_return_invoice_items').delete().eq('invoice_id', invId); } catch (_) {}
        try { await Supabase.instance.client.from('sales_return_invoices').delete().eq('id', invId); } catch (_) {}
        rethrow;
      }
      await _logAudit(srnId, 'invoiced', 'Draft SRI $vNum created — set prices in Sales Return Invoices tab');
      await Supabase.instance.client.from('voucher_audit_log').insert({
        'org_id': orgId, 'voucher_id': invId, 'voucher_type': 'SRI',
        'action': 'created', 'details': 'Generated from SRN ${_detail['voucher_number']}',
        'performed_by': userId,
      });
      _showSnack('$vNum created — open Sales Return Invoices to review prices and issue');
      _loadDetail(srnId); _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
    finally { if (mounted) setState(() => _generating = false); }
  }

  Future<void> _toggleLock() async {
    if (_isLocked && !_canUnlock) { _showSnack('Only admins can unlock'); return; }
    final newLocked = !_isLocked;
    final isSaved = (_detail['status'] as String? ?? '') == 'saved';
    final userId = ref.read(currentUserProvider)?.id;
    try {
      if (!newLocked) {
        // Cannot unlock once an invoice exists — void the SRI first.
        final existing = await Supabase.instance.client.from('sales_return_invoices')
            .select('id,voucher_number,is_voided').eq('srn_id', _detail['id'] as String);
        final active = (existing as List).where((e) => e['is_voided'] != true).toList();
        if (active.isNotEmpty) { _showSnack('Cannot unlock: SRI ${active.first['voucher_number']} exists. Void the invoice first.'); return; }
      }
      if (!newLocked && isSaved) {
        // Atomic: reverses the stock and reverts to draft in ONE transaction
        // (re-checks the SRI block server-side).
        await Supabase.instance.client.rpc('reverse_sales_return', params: {
          'p_id': _detail['id'],
          'p_user_id': userId,
        });
        _showSnack('Unlocked — reverted to draft, stock reversed');
      } else {
        await Supabase.instance.client.from('sales_returns').update({
          'is_locked': newLocked, 'locked_by': newLocked ? userId : null,
          'locked_at': newLocked ? DateTime.now().toUtc().toIso8601String() : null,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        }).eq('id', _detail['id']);
        await _logAudit(_detail['id'] as String, newLocked ? 'locked' : 'unlocked', null);
        _showSnack(newLocked ? 'Locked' : 'Unlocked');
      }
      _loadDetail(_detail['id'] as String); _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _void() async {
    if (!_canDelete) return;
    if (_isVoided) { _showSnack('Already voided'); return; }
    try {
      final invs = await Supabase.instance.client.from('sales_return_invoices')
          .select('id,voucher_number,is_voided').eq('srn_id', _detail['id'] as String);
      final active = (invs as List).where((e) => e['is_voided'] != true).toList();
      if (active.isNotEmpty) { _showSnack('Cannot void: SRI ${active.first['voucher_number']} exists. Void the invoice first.'); return; }
    } catch (e) { _showSnack(friendlyError('Could not check', e)); return; }
    final wasSaved = (_detail['status'] as String? ?? 'draft') != 'draft';
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Void Sales Return Note?'),
      content: Text('Void ${_detail['voucher_number']}?${wasSaved ? "\n\nStock will be reversed out of inventory." : ""}\n\nThe record is kept for the audit trail; this cannot be undone.'),
      actions: [TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger), onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Void'))],
    ));
    if (ok != true) return;
    try {
      // Atomic: reverses stock (if confirmed), voids, and writes the audit row
      // in ONE transaction. Re-checks the SRI block server-side.
      await Supabase.instance.client.rpc('void_sales_return', params: {
        'p_id': _detail['id'],
        'p_user_id': ref.read(currentUserProvider)?.id,
      });
      _showSnack('Voided');
      _loadDetail(_detail['id'] as String); _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _print() async {
    final user = ref.read(currentUserProvider);
    final cust = _detail['customers'] as Map?;
    await VoucherPdf.printVoucher(
      watermark: VoucherPdf.docMark(_detail),
      voucherNumber: _detail['voucher_number'] as String? ?? '-',
      voucherTypeLabel: 'Sales Return Note',
      orgName: user?.orgName ?? 'Opstation',
      branchName: _detail['branches']?['name'] as String?,
      date: _detail['voucher_date'] != null ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : null,
      customerOrSupplier: cust?['shop_name'] as String? ?? 'Walk-in',
      customerAddress: cust?['address'] as String?,
      customerContact: cust?['contact_person'] as String?,
      customerPhone: cust?['phone'] as String?,
      salespersonName: _meta.salespersonName,
      remarks: _remarksForPrint,
      lines: _items.where((it) => it['is_foc'] != true).map((it) => VoucherLine(
        product: it['products']?['name'] as String? ?? '-',
        sku: it['products']?['sku'] as String?, uom: it['uoms']?['abbreviation'] as String?,
        qty: (it['quantity'] as num?)?.toDouble() ?? 0,
      )).toList(),
      focLines: _items.any((it) => it['is_foc'] == true)
          ? _items.where((it) => it['is_foc'] == true).map((it) => VoucherLine(
              product: it['products']?['name'] as String? ?? '-',
              sku: it['products']?['sku'] as String?, uom: it['uoms']?['abbreviation'] as String?,
              qty: (it['quantity'] as num?)?.toDouble() ?? 0,
            )).toList()
          : null,
      preparedBy: _meta.preparedBy, footerNote: _meta.footerNote,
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
          ? const Center(child: Text('Select or create a Sales Return Note', style: TextStyle(fontSize: 16, color: AppTheme.textSecondary)))
          : _buildDetail(),
    ));
  }

  /// draft | confirmed (stock returned, waiting for its return invoice) | invoiced | voided
  static String _srnState(Map<String, dynamic> r) {
    if (r['is_voided'] == true) return 'voided';
    if (r['status'] == 'invoiced') return 'invoiced';
    if (r['is_locked'] == true) return 'confirmed';
    return 'draft';
  }

  Widget _buildList() {
    final q = _search.toLowerCase().trim();
    final searched = _returns.where((r) => matchesQuery('${r['voucher_number'] ?? ''} ${r['customers']?['shop_name'] ?? ''}', q)).toList();
    final filtered = searched.where((r) => _statusFilter == 'all' || _srnState(r) == _statusFilter).toList();
    int countOf(String v) => v == 'all' ? searched.length : searched.where((r) => _srnState(r) == v).length;
    return Container(decoration: const BoxDecoration(border: Border(right: BorderSide(color: AppTheme.border))), child: Column(children: [
      Padding(padding: const EdgeInsets.fromLTRB(20, 24, 20, 12), child: Row(children: [
        const Expanded(child: Text('Sales Return Notes', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700))),
        IconButton(icon: const Icon(Icons.add_circle, color: AppTheme.primary, size: 32), onPressed: _createNew, tooltip: 'New SRN'),
      ])),
      Padding(padding: const EdgeInsets.symmetric(horizontal: 20), child: TextField(
        decoration: const InputDecoration(hintText: 'Search SRN / customer…', prefixIcon: Icon(Icons.search, size: 18), isDense: true),
        onChanged: (v) => setState(() => _search = v))),
      const SizedBox(height: 8),
      Padding(padding: const EdgeInsets.symmetric(horizontal: 20), child: Align(
        alignment: Alignment.centerLeft,
        child: Wrap(spacing: 5, runSpacing: 6, children: [
          for (final p in const [
            ('all', 'All', false),
            ('draft', 'Draft', false),
            ('confirmed', 'Confirmed', true),
            ('invoiced', 'Invoiced', false),
            ('voided', 'Voided', false),
          ])
            VoucherFilterPill(
              label: p.$2, value: p.$1, current: _statusFilter,
              count: countOf(p.$1), urgent: p.$3,
              onTap: (v) => setState(() => _statusFilter = v),
            ),
        ]),
      )),
      const SizedBox(height: 12),
      Expanded(child: _listLoading ? const Center(child: CircularProgressIndicator())
          : filtered.isEmpty ? const Center(child: BranchEmptyHint('No SRNs yet.', style: TextStyle(color: AppTheme.textSecondary)))
          : VoucherSortedList(items: filtered, builder: (vsRows) => ListView.separated(itemCount: vsRows.length, separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (_, i) {
                final r = vsRows[i]; final sel = r['id'] == _selectedId;
                final voided = r['is_voided'] as bool? ?? false;
                return ListTile(dense: true, selected: sel, selectedTileColor: AppTheme.primary.withOpacity(0.06),
                  title: Row(children: [
                    Expanded(child: Text(r['voucher_number'] as String? ?? '-', style: TextStyle(fontWeight: FontWeight.w700, color: sel ? AppTheme.primary : null, decoration: voided ? TextDecoration.lineThrough : null))),
                    _SrnBadge(status: _srnState(r)),
                  ]),
                  subtitle: Text(r['customers']?['shop_name'] as String? ?? 'Walk-in', style: const TextStyle(fontSize: 11)),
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
    final status = _detail['status'] as String? ?? 'draft';
    final isInvoiced = status == 'invoiced';
    final narrow = paneWidth < 640;
    final title = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(_detail['voucher_number'] as String? ?? '-', style: TextStyle(fontSize: narrow ? 18 : 22, fontWeight: FontWeight.w700)),
      const Text('Sales Return Note', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, letterSpacing: 1.2)),
    ]);
    final actions = <Widget>[
          if (!_isVoided && _isDraft) ...[
            ElevatedButton.icon(icon: const Icon(Icons.check, size: 16), label: const Text('Confirm Return'), onPressed: _confirmReturn),
            const SizedBox(width: 8),
          ],
          if (!_isVoided && !isInvoiced && (_isDraft || _canUnlock))
            IconButton(icon: Icon(_isLocked ? Icons.lock_open : Icons.lock_outline, color: _isLocked ? Colors.orange : AppTheme.textSecondary),
                tooltip: _isLocked ? 'Unlock (admin)' : 'Lock', onPressed: _toggleLock),
          if (!_isVoided && _isLocked && !isInvoiced) ...[
            ElevatedButton.icon(icon: const Icon(Icons.receipt_long, size: 16), label: const Text('Generate Invoice'),
                style: ElevatedButton.styleFrom(backgroundColor: AppTheme.success), onPressed: _generateInvoice),
            const SizedBox(width: 8),
          ],
          if (_canEditDate) IconButton(icon: const Icon(Icons.edit_calendar_outlined, color: AppTheme.textSecondary), tooltip: 'Edit date', onPressed: _pickDate),
          IconButton(icon: const Icon(Icons.print_outlined, color: AppTheme.textSecondary), onPressed: _print),
          if (_canDelete && !_isVoided) IconButton(icon: const Icon(Icons.block, color: AppTheme.danger), tooltip: 'Void', onPressed: _void),
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Container(padding: EdgeInsets.fromLTRB(narrow ? 12 : 24, narrow ? 10 : 16, narrow ? 12 : 24, narrow ? 10 : 16), decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border))),
        child: narrow
            ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                title,
                const SizedBox(height: 6),
                Wrap(spacing: 0, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: actions),
              ])
            : Row(children: [
                title,
                const SizedBox(width: 12),
                // Buttons wrap onto a second line instead of running off the edge.
                Expanded(child: Wrap(alignment: WrapAlignment.end, crossAxisAlignment: WrapCrossAlignment.center, runSpacing: 4, children: actions)),
              ])),
      Expanded(child: SingleChildScrollView(padding: EdgeInsets.all(narrow ? 12 : 24), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 12, runSpacing: 8, children: [
          if (_canEditParty)
            Tooltip(
              message: 'Change customer',
              child: InkWell(
                onTap: _changeCustomer,
                borderRadius: BorderRadius.circular(6),
                child: _SrnChip(label: 'Customer', value: '${cust?['shop_name'] as String? ?? 'Walk-in'}  ✎'),
              ),
            )
          else if (!_isVoided && (_isLocked || _hasSri))
            Tooltip(
              message: _hasSri
                  ? 'Sales Return Invoice ${_sriRefs.join(', ')} exists — void it first to change the customer'
                  : 'Unlock the SRN to change the customer',
              child: _SrnChip(label: 'Customer', value: cust?['shop_name'] as String? ?? 'Walk-in'),
            )
          else
            _SrnChip(label: 'Customer', value: cust?['shop_name'] as String? ?? 'Walk-in'),
          _SrnChip(label: 'Date', value: _detail['voucher_date'] != null ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : '-'),
          if (_canEditBranch)
            Tooltip(message: 'Change branch', child: InkWell(
              onTap: _changeBranch, borderRadius: BorderRadius.circular(6),
              child: _SrnChip(label: 'Branch', value: '${_detail['branches']?['name'] as String? ?? '-'}  ✎')))
          else
            _SrnChip(label: 'Branch', value: _detail['branches']?['name'] as String? ?? '-'),
          _SrnChip(label: 'Status', value: _isVoided ? 'voided' : (_isLocked ? (_detail['status'] == 'invoiced' ? 'invoiced' : 'confirmed') : 'draft')),
          if (_isLocked) const _SrnLockedChip(),
        ]),
        _SrnInfoStrip(
          address: cust?['address'] as String?,
          contact: cust?['contact_person'] as String?,
          phone: cust?['phone'] as String?,
          salesperson: _meta.salespersonName,
          preparedBy: _meta.preparedBy,
        ),
        if (_isDraft) Container(margin: const EdgeInsets.only(top: 12), padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(color: Colors.blue.withOpacity(0.07), borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.blue.withOpacity(0.25))),
          child: const Row(children: [Icon(Icons.info_outline, size: 15, color: Colors.blue), SizedBox(width: 8),
            Expanded(child: Text('Add items, then Confirm Return. After confirming, generate the Sales Return Invoice to set prices.', style: TextStyle(fontSize: 12, color: Colors.blue)))])),
        const SizedBox(height: 16),
        Container(decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
          child: Column(children: [
            Container(padding: EdgeInsets.symmetric(horizontal: narrow ? 10 : 16, vertical: 10), decoration: const BoxDecoration(color: AppTheme.background, borderRadius: BorderRadius.vertical(top: Radius.circular(8))),
              child: const Row(children: [
                Expanded(flex: 5, child: Text('Product', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary))),
                Expanded(flex: 2, child: Text('UOM', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary))),
                Expanded(flex: 2, child: Text('Qty', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary), textAlign: TextAlign.right)),
                SizedBox(width: 44),
              ])),
            const Divider(height: 1),
            if (_items.where((i) => i['is_foc'] != true).isEmpty) const Padding(padding: EdgeInsets.symmetric(vertical: 20), child: Text('No items — add below', style: TextStyle(color: AppTheme.textSecondary))),
            ..._items.where((i) => i['is_foc'] != true).map((it) {
              final qty = (it['quantity'] as num?)?.toDouble() ?? 0;
              return Padding(padding: EdgeInsets.symmetric(horizontal: narrow ? 10 : 16, vertical: 8),
                child: Row(children: [
                  Expanded(flex: 5, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(it['products']?['name'] as String? ?? '-', style: const TextStyle(fontSize: 13)),
                    if (it['products']?['sku'] != null) Text(it['products']!['sku'] as String, style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
                  ])),
                  Expanded(flex: 2, child: Text(it['uoms']?['abbreviation'] as String? ?? '-', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
                  Expanded(flex: 2, child: Text(qty.toStringAsFixed(qty % 1 == 0 ? 0 : 2), textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w600))),
                  SizedBox(width: 44, child: _isDraft ? IconButton(icon: const Icon(Icons.delete_outline, size: 18, color: AppTheme.danger), onPressed: () => _deleteItem(it['id'] as String)) : null),
                ]));
            }),
            if (_isDraft) ...[
              const Divider(height: 1),
              Container(color: AppTheme.background, padding: EdgeInsets.symmetric(horizontal: narrow ? 10 : 16, vertical: 8),
                child: Flex(direction: narrow ? Axis.vertical : Axis.horizontal, crossAxisAlignment: narrow ? CrossAxisAlignment.stretch : CrossAxisAlignment.center, children: [
                  _flexOrFull(narrow, 5, Builder(builder: (ctx) {
                    final sel = _addProductId == null ? null : _products.firstWhere((x) => x['id'] == _addProductId, orElse: () => <String, dynamic>{});
                    final name = (sel == null || sel.isEmpty) ? null : sel['name'] as String?;
                    return InkWell(
                      onTap: _pickAddProduct,
                      child: InputDecorator(
                        decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 10), border: OutlineInputBorder()),
                        child: Row(children: [
                          Expanded(child: Text(name ?? 'Pick product', maxLines: 1, overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12.5, color: name == null ? AppTheme.textSecondary : Colors.black87))),
                          const Icon(Icons.arrow_drop_down, size: 20, color: AppTheme.textSecondary),
                        ]),
                      ),
                    );
                  })),
                  if (narrow) const SizedBox(height: 8),
                  _addControls(narrow, [
                  Expanded(flex: 2, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: DropdownButtonFormField<String>(value: _addUomId, isDense: true, isExpanded: true,
                      decoration: const InputDecoration(hintText: 'UOM', isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 6, vertical: 6)),
                      items: _uoms.map((u) => DropdownMenuItem<String>(value: u['id'] as String, child: Text(u['abbreviation'] as String? ?? '', style: const TextStyle(fontSize: 12)))).toList(),
                      onChanged: (v) => setState(() => _addUomId = v)))),
                  Expanded(flex: 2, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: TextField(controller: _addQtyCtrl, focusNode: _addQtyFocus, decoration: const InputDecoration(hintText: 'Qty', isDense: true), textAlign: TextAlign.right,
                        keyboardType: const TextInputType.numberWithOptions(decimal: true), textInputAction: TextInputAction.done, onSubmitted: (_) => _addItemAndPickNext()))),
                  SizedBox(width: 44, child: IconButton(icon: const Icon(Icons.add_circle, color: AppTheme.primary), tooltip: 'Add', onPressed: _addItem)),
                  ]),
                ])),
            ],
          ])),
        _focSection(narrow),
        const SizedBox(height: 8),
        Align(alignment: Alignment.centerRight, child: Builder(builder: (_) {
          final totalQty = _items.fold<double>(0, (s, it) => s + ((it['quantity'] as num?)?.toDouble() ?? 0));
          final tq = totalQty == totalQty.roundToDouble() ? totalQty.toStringAsFixed(0) : totalQty.toStringAsFixed(2);
          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(color: AppTheme.background, borderRadius: BorderRadius.circular(6), border: Border.all(color: AppTheme.border)),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Text('${_items.length} item(s)', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
              const SizedBox(width: 14),
              const Text('Total Qty: ', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
              Text(tq, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: AppTheme.primary)),
            ]),
          );
        })),
        const SizedBox(height: 16),
        _remarksCard(),
        const SizedBox(height: 16),
        _SrnAuditTrail(voucherId: _selectedId ?? ''),
      ]))),
    ]);
  }

  // Phone: the product picker takes the full width, then UOM / Qty / Add on
  // the next line. Desktop: everything on one line as before.
  Widget _flexOrFull(bool narrow, int flex, Widget child) => narrow ? child : Expanded(flex: flex, child: child);
  Widget _addControls(bool narrow, List<Widget> children) => narrow
      ? Row(children: children)
      : Expanded(flex: 4, child: Row(children: children));
}

class _CustomerPickDialog extends StatefulWidget {
  final List<Map<String, dynamic>> customers;
  const _CustomerPickDialog({required this.customers});
  @override State<_CustomerPickDialog> createState() => _CustomerPickDialogState();
}
class _CustomerPickDialogState extends State<_CustomerPickDialog> {
  String _q = '';
  @override Widget build(BuildContext context) {
    final q = _q.toLowerCase();
    final filtered = widget.customers.where((c) => matchesQuery('${c['shop_name'] ?? ''} ${c['code'] ?? ''}', q)).toList();
    return AlertDialog(
      title: Text('Select Customer  ·  ${widget.customers.length} total'),
      content: SizedBox(width: 480, height: 440, child: Column(children: [
        TextField(decoration: const InputDecoration(hintText: 'Search name / code…', prefixIcon: Icon(Icons.search, size: 18), isDense: true), onChanged: (v) => setState(() => _q = v), autofocus: true),
        const SizedBox(height: 12),
        Expanded(child: filtered.isEmpty ? const Center(child: Text('No customers.', style: TextStyle(color: AppTheme.textSecondary)))
          : ListView.separated(itemCount: filtered.length, separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (_, i) { final c = filtered[i]; return ListTile(dense: true,
                title: Text(c['shop_name'] as String? ?? '-', style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: c['code'] != null ? Text(c['code'] as String, style: const TextStyle(fontSize: 11)) : null,
                onTap: () => Navigator.pop(context, c)); })),
      ])),
      actions: [TextButton(onPressed: () => Navigator.pop(context, null), child: const Text('Cancel'))],
    );
  }
}

class _SrnInfoStrip extends StatelessWidget {
  final String? address, contact, phone, salesperson, preparedBy;
  const _SrnInfoStrip({this.address, this.contact, this.phone, this.salesperson, this.preparedBy});
  @override Widget build(BuildContext context) {
    final tiles = <Widget>[
      if (address != null && address!.trim().isNotEmpty) _t(Icons.location_on_outlined, 'Address', address!),
      if (contact != null && contact!.isNotEmpty) _t(Icons.account_circle_outlined, 'Contact', contact!),
      if (phone != null && phone!.isNotEmpty) _t(Icons.phone_outlined, 'Phone', phone!),
      if (salesperson != null && salesperson!.isNotEmpty) _t(Icons.person_pin_outlined, 'Salesperson', salesperson!),
    ];
    if (tiles.isEmpty && (preparedBy == null || preparedBy!.isEmpty)) return const SizedBox.shrink();
    return Container(margin: const EdgeInsets.only(top: 8), padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: AppTheme.background, border: Border.all(color: AppTheme.border), borderRadius: BorderRadius.circular(8)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (tiles.isNotEmpty) Wrap(spacing: 24, runSpacing: 8, children: tiles),
        if (preparedBy != null && preparedBy!.isNotEmpty) ...[
          if (tiles.isNotEmpty) const SizedBox(height: 8),
          Row(children: [const Icon(Icons.draw_outlined, size: 14, color: AppTheme.textSecondary), const SizedBox(width: 6),
            Text('Prepared by: $preparedBy', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary, fontStyle: FontStyle.italic))]),
        ],
      ]));
  }
  Widget _t(IconData icon, String label, String val) => ConstrainedBox(constraints: const BoxConstraints(maxWidth: 300),
    child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      Icon(icon, size: 16, color: AppTheme.textSecondary), const SizedBox(width: 6),
      Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        Text(label, style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
        Text(val, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500)),
      ]),
    ]));
}

class _SrnChip extends StatelessWidget { final String label, value; const _SrnChip({required this.label, required this.value}); @override Widget build(BuildContext context) => Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(6), border: Border.all(color: AppTheme.border)), child: Row(mainAxisSize: MainAxisSize.min, children: [Text('$label: ', style: const TextStyle(color: AppTheme.textSecondary, fontSize: 11)), Text(value, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12))])); }
class _SrnLockedChip extends StatelessWidget { const _SrnLockedChip(); @override Widget build(BuildContext context) => Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6), decoration: BoxDecoration(color: Colors.orange.withOpacity(0.1), borderRadius: BorderRadius.circular(6), border: Border.all(color: Colors.orange.withOpacity(0.4))), child: const Row(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.lock_outline, size: 12, color: Colors.orange), SizedBox(width: 4), Text('Locked', style: TextStyle(fontSize: 11, color: Colors.orange, fontWeight: FontWeight.w600))])); }
class _SrnBadge extends StatelessWidget {
  final String status; const _SrnBadge({required this.status});
  @override Widget build(BuildContext context) {
    Color bg; Color fg;
    switch (status) { case 'confirmed': bg = AppTheme.primary.withOpacity(0.12); fg = AppTheme.primary; break; case 'invoiced': bg = Colors.purple.withOpacity(0.12); fg = Colors.purple; break; case 'voided': bg = AppTheme.danger.withOpacity(0.12); fg = AppTheme.danger; break; default: bg = Colors.orange.withOpacity(0.12); fg = Colors.orange; }
    return Container(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2), decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(4)), child: Text(status, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: fg)));
  }
}

class _SrnAuditTrail extends StatelessWidget {
  final String voucherId; const _SrnAuditTrail({required this.voucherId});
  @override Widget build(BuildContext context) {
    if (voucherId.isEmpty) return const SizedBox.shrink();
    return FutureBuilder<List<dynamic>>(
      future: Supabase.instance.client.from('voucher_audit_log').select('*, users(name)').eq('voucher_id', voucherId).eq('voucher_type', 'SRN').order('created_at', ascending: false).limit(20),
      builder: (ctx, snap) {
        if (!snap.hasData || (snap.data as List).isEmpty) return Container(margin: const EdgeInsets.only(top: 4), padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)), child: const Row(children: [Icon(Icons.history, size: 14, color: AppTheme.textSecondary), SizedBox(width: 8), Text('No activity logged yet', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))]));
        final entries = List<Map<String, dynamic>>.from(snap.data!);
        return Container(margin: const EdgeInsets.only(top: 4), padding: const EdgeInsets.all(12), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Audit Trail', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary, letterSpacing: 0.6)), const SizedBox(height: 8),
            ...entries.map((e) { final a = e['action'] as String? ?? '-'; final ts = e['created_at'] != null ? DateFormat(orgTime('d MMM HH:mm')).format(DateTime.parse(e['created_at'] as String).toLocal()) : ''; final d = e['details'] as String? ?? ''; Color color; switch (a) { case 'created': color = AppTheme.primary; break; case 'confirmed': case 'invoiced': color = AppTheme.success; break; case 'deleted': color = AppTheme.danger; break; case 'locked': color = Colors.orange; break; default: color = AppTheme.textSecondary; } return Padding(padding: const EdgeInsets.symmetric(vertical: 3), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [Icon(Icons.history, size: 13, color: color), const SizedBox(width: 8), Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Row(children: [Text(a, style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12, color: color)), const Spacer(), Text(ts, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary))]), if (d.isNotEmpty) Text(d, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary))]))])); }),
          ]));
      });
  }
}
