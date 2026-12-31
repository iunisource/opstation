import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/layout/main_layout.dart' show selectedBranchProvider;
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';
import '../../../core/widgets/product_picker.dart';
import '../../auth/auth_controller.dart';

/// Sales → Sample Issuance (SQL 562). Give products to a customer as samples: pick the customer,
/// say when they should come back, write a remark (required), add products the same keyboard-only
/// way as a Sales Order. Stock leaves the branch (no accounting entry); see the Sample Report.
class ErpSampleIssuanceScreen extends ConsumerStatefulWidget {
  const ErpSampleIssuanceScreen({super.key});
  @override
  ConsumerState<ErpSampleIssuanceScreen> createState() => _ErpSampleIssuanceScreenState();
}

class _Line {
  final String productId;
  final String name;
  final String? sku;
  final String? uomId;
  final String uom;
  final TextEditingController qty;
  _Line(this.productId, this.name, this.sku, this.uomId, this.uom, double q)
      : qty = TextEditingController(text: _plain(q));
  double get q => double.tryParse(qty.text.trim()) ?? 0;
}

String _plain(num v) => v == v.roundToDouble() ? v.toInt().toString() : v.toString();

class _ErpSampleIssuanceScreenState extends ConsumerState<ErpSampleIssuanceScreen> {
  bool _loading = true;
  bool _saving = false;
  List<Map<String, dynamic>> _products = [];
  List<Map<String, dynamic>> _customers = []; // id, name (shop name), sku (code)
  Map<String, String> _uomAbbr = {};
  Map<String, double> _inHand = {};
  String? _loadedBranch;

  Map<String, dynamic>? _customer;
  DateTime _date = DateTime.now();
  final _dueCtrl = TextEditingController(text: '7');
  final _remarkCtrl = TextEditingController();
  final _addQtyCtrl = TextEditingController(text: '1');
  final _dueFocus = FocusNode();
  final _remarkFocus = FocusNode();
  final _qtyFocus = FocusNode();
  final _issueFocus = FocusNode();
  final List<_Line> _lines = [];
  Map<String, dynamic>? _addProduct;
  bool _autoOpened = false;

  String? get _orgId => ref.read(currentUserProvider)?.orgId;
  String? get _branchId => ref.read(selectedBranchProvider)?['id'] as String?;

  @override
  void initState() {
    super.initState();
    _loadCatalog();
  }

  @override
  void dispose() {
    for (final l in _lines) { l.qty.dispose(); }
    _dueCtrl.dispose();
    _remarkCtrl.dispose();
    _addQtyCtrl.dispose();
    _dueFocus.dispose();
    _remarkFocus.dispose();
    _qtyFocus.dispose();
    _issueFocus.dispose();
    super.dispose();
  }

  void _snack(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating));
  }

  Future<void> _loadCatalog() async {
    final orgId = _orgId;
    if (orgId == null) { setState(() => _loading = false); return; }
    final c = Supabase.instance.client;
    try {
      Future<List<Map<String, dynamic>>> custPage(int i) async => List<Map<String, dynamic>>.from(await c
          .from('customers').select('id, shop_name, code, is_active')
          .eq('org_id', orgId).order('shop_name').order('id').range(i * 1000, i * 1000 + 999));
      final res = await Future.wait<dynamic>([
        c.from('products').select('id, name, sku, barcode, base_uom_id')
            .eq('org_id', orgId).eq('is_active', true).order('name').limit(10000),
        c.from('uoms').select('id, abbreviation').eq('org_id', orgId),
        Future.wait([for (var i = 0; i < 4; i++) custPage(i)]),
      ]);
      final pages = res[2] as List<List<Map<String, dynamic>>>;
      final rows = [for (final p in pages) ...p];
      var last = pages.last.length;
      var next = 4;
      while (last == 1000) {
        final pg = await custPage(next++);
        rows.addAll(pg);
        last = pg.length;
      }
      if (!mounted) return;
      setState(() {
        _products = List<Map<String, dynamic>>.from(res[0] as List);
        _uomAbbr = {for (final u in res[1] as List) '${u['id']}': '${u['abbreviation'] ?? ''}'};
        _customers = [
          for (final r in rows)
            if (r['is_active'] != false)
              {'id': r['id'], 'name': r['shop_name'] ?? '-', 'sku': r['code']}
        ];
        _loading = false;
      });
      await _loadInHand();
      _maybeAutoOpen();
    } catch (e) {
      if (mounted) setState(() => _loading = false);
      _snack(friendlyError('Could not load', e));
    }
  }

  Future<void> _loadInHand() async {
    final orgId = _orgId, branch = _branchId;
    if (orgId == null || branch == null) return;
    try {
      final rows = await Supabase.instance.client
          .from('inventory_stock').select('product_id, quantity').eq('org_id', orgId).eq('branch_id', branch);
      final m = <String, double>{};
      for (final r in rows as List) {
        m['${r['product_id']}'] = (m['${r['product_id']}'] ?? 0) + ((r['quantity'] as num?)?.toDouble() ?? 0);
      }
      if (mounted) setState(() { _inHand = m; _loadedBranch = branch; });
    } catch (_) {}
  }

  // Straight away ask who the samples are for, so the whole thing can be done from the keyboard.
  void _maybeAutoOpen() {
    if (_autoOpened || !mounted || _customer != null) return;
    _autoOpened = true;
    WidgetsBinding.instance.addPostFrameCallback((_) => _pickCustomer());
  }

  Future<void> _pickCustomer() async {
    final c = await pickProduct(context, _customers, title: 'Select customer');
    if (c == null || c.isEmpty) return;
    setState(() => _customer = c);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _dueCtrl.selection = TextSelection(baseOffset: 0, extentOffset: _dueCtrl.text.length);
      _dueFocus.requestFocus();
    });
  }

  Future<void> _pickDate() async {
    final d = await showDatePicker(
        context: context, initialDate: _date, firstDate: DateTime(2020), lastDate: DateTime.now().add(const Duration(days: 1)));
    if (d != null) setState(() => _date = d);
  }

  // Product picker loop: pick → Qty → Enter adds the line and reopens the picker; Esc ends it.
  Future<bool> _pickAddProduct() async {
    final p = await pickProduct(context, _products, title: 'Add product');
    if (p == null || p.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _issueFocus.requestFocus(); });
      return false;
    }
    setState(() { _addProduct = p; _addQtyCtrl.text = '1'; });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _addQtyCtrl.selection = TextSelection(baseOffset: 0, extentOffset: _addQtyCtrl.text.length);
      _qtyFocus.requestFocus();
    });
    return true;
  }

  bool _addLine() {
    final p = _addProduct;
    if (p == null) { _snack('Pick a product first'); return false; }
    final q = double.tryParse(_addQtyCtrl.text.trim()) ?? 0;
    if (q <= 0) { _snack('Quantity must be more than zero'); return false; }
    final pid = '${p['id']}';
    final have = _inHand[pid] ?? 0;
    final already = _lines.where((l) => l.productId == pid).fold<double>(0, (s, l) => s + l.q);
    if (q + already > have) {
      _snack('Not enough stock: ${p['name']} has ${_plain(have)} in hand'
          '${already > 0 ? ' (${_plain(already)} already on this list)' : ''}');
      return false;
    }
    final uomId = p['base_uom_id'] as String?;
    final existing = _lines.where((l) => l.productId == pid).toList();
    setState(() {
      if (existing.isNotEmpty) {
        existing.first.qty.text = _plain(existing.first.q + q);
      } else {
        _lines.add(_Line(pid, '${p['name']}', p['sku'] as String?, uomId, uomId == null ? '' : (_uomAbbr[uomId] ?? ''), q));
      }
      _addProduct = null;
      _addQtyCtrl.text = '1';
    });
    return true;
  }

  Future<void> _addAndNext() async {
    if (!_addLine()) return;
    await Future.delayed(const Duration(milliseconds: 50));
    if (!mounted) return;
    await _pickAddProduct();
  }

  Future<void> _issue() async {
    final orgId = _orgId, branch = _branchId;
    if (_saving) return;
    if (orgId == null || branch == null) { _snack('Select a branch first'); return; }
    if (_customer == null) { _snack('Select the customer'); return; }
    if (_remarkCtrl.text.trim().isEmpty) { _snack('A remark is required'); _remarkFocus.requestFocus(); return; }
    final lines = _lines.where((l) => l.q > 0).toList();
    if (lines.isEmpty) { _snack('Add at least one product'); return; }
    final due = int.tryParse(_dueCtrl.text.trim()) ?? 0;
    setState(() => _saving = true);
    try {
      final res = await Supabase.instance.client.rpc('sample_issue_create', params: {
        'p_org': orgId,
        'p_branch': branch,
        'p_customer': _customer!['id'],
        'p_date': DateFormat('yyyy-MM-dd').format(_date),
        'p_due_days': due,
        'p_remark': _remarkCtrl.text.trim(),
        'p_items': [
          for (final l in lines) {'product_id': l.productId, 'uom_id': l.uomId, 'quantity': l.q}
        ],
      });
      final no = (res is Map ? res['voucher_number'] : null) ?? '';
      _snack('Sample $no issued');
      for (final l in _lines) { l.qty.dispose(); }
      setState(() {
        _lines.clear();
        _customer = null;
        _remarkCtrl.clear();
        _addProduct = null;
        _autoOpened = false;
      });
      await _loadInHand();
      _maybeAutoOpen();
    } catch (e) {
      _snack(friendlyError('That did not save', e));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  InputDecoration _dec(String label, {String? hint, bool required = false}) => InputDecoration(
      labelText: required ? '$label *' : label, hintText: hint, isDense: true, border: const OutlineInputBorder(),
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12));

  @override
  Widget build(BuildContext context) {
    final branch = ref.watch(selectedBranchProvider);
    final branchId = branch?['id'] as String?;
    if (branchId != null && _loadedBranch != null && _loadedBranch != branchId) {
      // Branch switched from the top bar: the stock check must follow it.
      WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _loadInHand(); });
    }
    final narrow = MediaQuery.of(context).size.width < 760;
    return Container(
      color: AppTheme.background,
      child: _loading
          ? const Center(child: CircularProgressIndicator())
          : SingleChildScrollView(
              padding: EdgeInsets.all(narrow ? 16 : 32),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 980),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      Expanded(
                        child: Text('Sample Issuance',
                            style: TextStyle(fontSize: narrow ? 22 : 28, fontWeight: FontWeight.w800)),
                      ),
                      OutlinedButton.icon(
                        onPressed: () => context.go('/erp/sample-report'),
                        icon: const Icon(Icons.list_alt_outlined, size: 18),
                        label: const Text('Sample Report'),
                      ),
                    ]),
                    const SizedBox(height: 4),
                    Text(
                        'Stock leaves ${branch?['name'] ?? 'the selected branch'} now. No accounting entry is made. '
                        'Record the return when the samples come back.',
                        style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13)),
                    const SizedBox(height: 18),
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                          color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Wrap(spacing: 12, runSpacing: 12, crossAxisAlignment: WrapCrossAlignment.start, children: [
                          SizedBox(
                            width: narrow ? double.infinity : 380,
                            child: InkWell(
                              onTap: _pickCustomer,
                              child: InputDecorator(
                                decoration: _dec('Customer', required: true),
                                child: Row(children: [
                                  Expanded(
                                    child: Text(_customer == null ? 'Select customer…' : '${_customer!['name']}'
                                        '${(_customer!['sku'] ?? '').toString().isEmpty ? '' : '  ·  ${_customer!['sku']}'}',
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(color: _customer == null ? AppTheme.primary : Colors.black87)),
                                  ),
                                  const Icon(Icons.arrow_drop_down, color: AppTheme.textSecondary),
                                ]),
                              ),
                            ),
                          ),
                          SizedBox(
                            width: 150,
                            child: InkWell(
                              onTap: _pickDate,
                              child: InputDecorator(
                                decoration: _dec('Date'),
                                child: Text(DateFormat('d MMM yyyy').format(_date)),
                              ),
                            ),
                          ),
                          SizedBox(
                            width: 200,
                            child: TextField(
                              controller: _dueCtrl,
                              focusNode: _dueFocus,
                              keyboardType: TextInputType.number,
                              decoration: _dec('Return due in (days)', hint: '0 = no reminder'),
                              onSubmitted: (_) => _remarkFocus.requestFocus(),
                            ),
                          ),
                        ]),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _remarkCtrl,
                          focusNode: _remarkFocus,
                          maxLines: 2,
                          textInputAction: TextInputAction.done,
                          decoration: _dec('Remark', hint: 'Why these samples are being given (required)', required: true),
                          onSubmitted: (_) => _pickAddProduct(),
                        ),
                      ]),
                    ),
                    const SizedBox(height: 16),
                    Container(
                      decoration: BoxDecoration(
                          color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
                      child: Column(children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                          decoration: const BoxDecoration(
                              color: Color(0xFFF8FAFC),
                              borderRadius: BorderRadius.only(topLeft: Radius.circular(10), topRight: Radius.circular(10))),
                          child: const Row(children: [
                            Expanded(flex: 5, child: Text('Product', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12))),
                            Expanded(flex: 2, child: Text('In hand', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12))),
                            Expanded(flex: 2, child: Text('Qty', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12))),
                            SizedBox(width: 40),
                          ]),
                        ),
                        if (_lines.isEmpty)
                          const Padding(
                            padding: EdgeInsets.all(20),
                            child: Text('No products yet. Press Enter on the remark, or use “+ Add product” below.',
                                style: TextStyle(color: AppTheme.textSecondary, fontSize: 13)),
                          ),
                        for (var i = 0; i < _lines.length; i++) ...[
                          const Divider(height: 1),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                            child: Row(children: [
                              Expanded(
                                flex: 5,
                                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                  Text(_lines[i].name, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                                  if ((_lines[i].sku ?? '').isNotEmpty)
                                    Text(_lines[i].sku!, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                                ]),
                              ),
                              Expanded(flex: 2, child: Text(_plain(_inHand[_lines[i].productId] ?? 0), style: const TextStyle(fontSize: 13))),
                              Expanded(
                                flex: 2,
                                child: Row(children: [
                                  SizedBox(
                                    width: 80,
                                    child: TextField(
                                      controller: _lines[i].qty,
                                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                      decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(),
                                          contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 8)),
                                      style: const TextStyle(fontSize: 13),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Text(_lines[i].uom, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                                ]),
                              ),
                              SizedBox(
                                width: 40,
                                child: IconButton(
                                  tooltip: 'Remove',
                                  icon: const Icon(Icons.close, size: 18, color: AppTheme.danger),
                                  onPressed: () => setState(() { _lines[i].qty.dispose(); _lines.removeAt(i); }),
                                ),
                              ),
                            ]),
                          ),
                        ],
                        const Divider(height: 1),
                        Padding(
                          padding: const EdgeInsets.all(12),
                          child: Row(children: [
                            Expanded(
                              flex: 5,
                              child: InkWell(
                                onTap: _pickAddProduct,
                                child: InputDecorator(
                                  decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(),
                                      contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 10)),
                                  child: Row(children: [
                                    Expanded(
                                      child: Text(_addProduct == null ? '+ Add product' : '${_addProduct!['name']}',
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                              fontSize: 13, color: _addProduct == null ? AppTheme.primary : Colors.black87)),
                                    ),
                                    const Icon(Icons.arrow_drop_down, size: 20, color: AppTheme.textSecondary),
                                  ]),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              flex: 2,
                              child: Text(_addProduct == null ? '' : 'In hand: ${_plain(_inHand['${_addProduct!['id']}'] ?? 0)}',
                                  style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                            ),
                            Expanded(
                              flex: 2,
                              child: TextField(
                                controller: _addQtyCtrl,
                                focusNode: _qtyFocus,
                                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                textInputAction: TextInputAction.done,
                                decoration: const InputDecoration(hintText: 'Qty', isDense: true, border: OutlineInputBorder(),
                                    contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 10)),
                                onSubmitted: (_) => _addAndNext(),
                              ),
                            ),
                            SizedBox(
                              width: 40,
                              child: IconButton(
                                tooltip: 'Add',
                                icon: const Icon(Icons.add_circle, color: AppTheme.primary, size: 22),
                                onPressed: _addLine,
                              ),
                            ),
                          ]),
                        ),
                      ]),
                    ),
                    const SizedBox(height: 18),
                    Align(
                      alignment: Alignment.centerRight,
                      child: ElevatedButton.icon(
                        focusNode: _issueFocus,
                        onPressed: _saving ? null : _issue,
                        icon: _saving
                            ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                            : const Icon(Icons.outbox_outlined, size: 18),
                        label: const Text('Issue samples'),
                      ),
                    ),
                  ]),
                ),
              ),
            ),
    );
  }
}
