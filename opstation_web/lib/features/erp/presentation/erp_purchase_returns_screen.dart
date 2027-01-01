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
import '../widgets/void_flow.dart';
import '../../../core/utils/friendly_error.dart';
import 'package:opstation_web/core/widgets/branch_empty_hint.dart';
import 'package:opstation_web/core/widgets/voucher_sort.dart';
import '../../../core/format/time_format.dart';
import '../../../core/widgets/adaptive_header_row.dart';
import '../services/voucher_prefix.dart';

/// Purchase Return Notes (SRN) — open-ended return documents.
///
/// Acts like an SO for returns: pick a customer (or walk-in), then add ANY
/// products at ANY qty/price/discount. No stock movement at this stage —
/// that happens on the future "Sales Return Invoice" which consumes an SRN.
class ErpPurchaseReturnsScreen extends ConsumerStatefulWidget {
  const ErpPurchaseReturnsScreen({super.key});
  @override
  ConsumerState<ErpPurchaseReturnsScreen> createState() => _ErpPurchaseReturnsScreenState();
}

class _ErpPurchaseReturnsScreenState extends ConsumerState<ErpPurchaseReturnsScreen> {
  List<Map<String, dynamic>> _returns = [];
  List<Map<String, dynamic>> _products = [];
  List<Map<String, dynamic>> _uoms = [];
  List<Map<String, dynamic>> _suppliers = [];

  String? _selectedId;
  Map<String, dynamic> _detail = {};
  List<Map<String, dynamic>> _items = [];
  VoucherMeta _meta = VoucherMeta();

  bool _listLoading = true;
  // Admin Settings → "Purchase returns can exceed stock" (org.purchase_return_allow_short_stock).
  bool _allowShortStock = false;
  bool _detailLoading = false;
  String _search = '';
  String _filter = 'all';
  int _addRowKey = 0;

  // inline add row state
  String? _addProductId;
  String? _addUomId;
  final _addQtyCtrl  = TextEditingController(text: '1');

  @override
  void initState() { super.initState(); _loadList(); _loadLookups(); }

  @override
  void dispose() {
    _addQtyCtrl.dispose();
    _remarksCtrl.dispose();
    super.dispose();
  }

  String? get _orgId => ref.read(currentUserProvider)?.orgId;
  String? get _branchId => ref.read(selectedBranchProvider)?['id'] as String?;
  bool get _canDelete {
    final role = ref.read(currentUserProvider)?.role;
    return role == WebUserRole.masterAdmin || role == WebUserRole.admin;
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating));
  }

  Future<void> _loadLookups() async {
    final orgId = _orgId;
    if (orgId == null) return;
    try {
      final client = Supabase.instance.client;
      try {
        final cfg = await client.from('app_config').select('value').eq('org_id', orgId)
            .eq('key', 'org.purchase_return_allow_short_stock').maybeSingle();
        _allowShortStock = '${cfg?['value'] ?? ''}' == 'true';
      } catch (_) {}
      final p = await client.from('products')
          .select('id, name, sku, base_uom_id, cost_price')
          .eq('org_id', orgId).eq('is_active', true).order('name').limit(10000);
      final u = await client.from('uoms').select().eq('org_id', orgId).order('name');
      // Paginated customer fetch
      final List<Map<String, dynamic>> c = [];
      const pageSize = 1000;
      var offset = 0;
      while (true) {
        final page = await client.from('suppliers').select('id, name')
            .eq('org_id', orgId).eq('is_active', true).order('name')
            .range(offset, offset + pageSize - 1);
        c.addAll(List<Map<String, dynamic>>.from(page));
        if (page.length < pageSize) break;
        offset += pageSize;
      }
      setState(() {
        _products = List<Map<String, dynamic>>.from(p);
        _uoms = List<Map<String, dynamic>>.from(u);
        _suppliers = c;
      });
    } catch (e) {
      // ignore: avoid_print
      print('[PRN] loadLookups error: $e');
    }
  }

  Future<void> _loadList() async {
    final orgId = _orgId; final branchId = _branchId;
    if (orgId == null) return;
    setState(() => _listLoading = true);
    try {
      var q = Supabase.instance.client.from('purchase_returns')
          .select('id, voucher_number, voucher_date, grand_total, status, is_voided, supplier_id, suppliers(name)')
          .eq('org_id', orgId);
      if (branchId != null) q = q.eq('branch_id', branchId);
      final returns = await q
          .order('voucher_date', ascending: false)
          .order('voucher_number', ascending: false)
          .limit(2000);
      setState(() {
        _returns = List<Map<String, dynamic>>.from(returns);
        _listLoading = false;
      });
    } catch (e) {
      // ignore: avoid_print
      print('[PRN] loadList error: $e');
      _showSnack(friendlyError('Failed to load list', e));
      setState(() => _listLoading = false);
    }
  }

  Future<void> _loadDetail(String id) async {
    setState(() { _detailLoading = true; _selectedId = id; });
    try {
      final client = Supabase.instance.client;
      final ret = await client.from('purchase_returns')
          .select('*, suppliers(*), branches(name)')
          .eq('id', id).single();
      final items = await client.from('purchase_return_items')
          .select('*, products(name, sku), uoms(abbreviation)')
          .eq('return_id', id);
      final meta = await VoucherMeta.fetch(
        orgId: _orgId ?? '',
        customerId: ret['supplier_id'] as String?,
        createdById: ret['created_by'] as String?,
      );
      setState(() {
        _detail = Map<String, dynamic>.from(ret);
        _remarksCtrl.text = (ret['remarks'] as String?) ?? '';
        _items = List<Map<String, dynamic>>.from(items);
        _meta = meta;
        _detailLoading = false;
      });
    } catch (e) {
      // ignore: avoid_print
      print('[PRN] loadDetail error: $e');
      _showSnack(friendlyError('Failed to load detail', e));
      setState(() => _detailLoading = false);
    }
  }

  Future<void> _logAudit(String id, String action, String? details) async {
    try {
      await Supabase.instance.client.from('voucher_audit_log').insert({
        'org_id': _orgId,
        'voucher_id': id, 'voucher_type': 'PRN',
        'action': action, 'details': details,
        'performed_by': ref.read(currentUserProvider)?.id,
      });
    } catch (_) {}
  }

  bool get _isLocked => _detail['is_locked'] as bool? ?? false;
  bool get _isDraft  => (_detail['status'] as String? ?? 'draft') == 'draft';
  bool get _canEdit  => !_isLocked;
  bool get _isVoided => isVoidedRow(_detail);

  // ── Remarks ────────────────────────────────────────────────────────────────
  // Free text about this Purchase Return Note; printed on the note. Editable on a draft; admins can
  // still correct it after it is saved (not on a voided note).
  final _remarksCtrl = TextEditingController();
  bool _remarksSaving = false;
  bool get _canEditRemarks => !_isVoided && ((_isDraft && !_isLocked) || _canDelete);

  Future<void> _saveRemarks({bool quiet = false}) async {
    final id = _detail['id'] as String?;
    if (id == null) return;
    final v = _remarksCtrl.text.trim();
    if (v == ((_detail['remarks'] as String?) ?? '').trim()) return;
    setState(() => _remarksSaving = true);
    try {
      await Supabase.instance.client.from('purchase_returns').update({'remarks': v.isEmpty ? null : v}).eq('id', id);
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

  Widget _remarksCard() {
    final shown = ((_detail['remarks'] as String?) ?? '').trim();
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Expanded(child: Text('Remarks', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700))),
          if (_canEditRemarks)
            TextButton.icon(
              onPressed: _remarksSaving ? null : () => _saveRemarks(),
              icon: _remarksSaving
                  ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.save_outlined, size: 15),
              label: const Text('Save'),
            ),
        ]),
        const SizedBox(height: 6),
        if (_canEditRemarks)
          TextField(
            controller: _remarksCtrl,
            minLines: 2,
            maxLines: 5,
            decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), hintText: 'Remarks (shown on the printed note)'),
          )
        else
          Text(shown.isEmpty ? '—' : shown, style: const TextStyle(fontSize: 13)),
      ]),
    );
  }

  // ── Create new SRN (open-ended) ────────────────────────────────────────────
  Future<void> _createNew() async {
    final orgId = _orgId; final branchId = _branchId;
    if (orgId == null || branchId == null) { _showSnack('Select a branch first'); return; }

    // Pick customer (or walk-in)
    final picked = await showDialog<Map<String, dynamic>?>(
      context: context,
      builder: (_) => _SupplierSelectDialog(suppliers: _suppliers),
    );
    if (picked == null) return;  // cancelled

    setState(() => _detailLoading = true);
    try {
      final year = DateTime.now().year;
      final nextNum = await Supabase.instance.client.rpc('next_voucher_number',
          params: {'p_org_id': orgId, 'p_branch_id': branchId, 'p_type': 'PRN', 'p_year': year});
      final voucherNum = '${await VoucherPrefix.of(orgId)}PRN-$year-${nextNum.toString().padLeft(4, '0')}';
      final retId = 'pr_${DateTime.now().millisecondsSinceEpoch}';
      final userId = ref.read(currentUserProvider)?.id;

      await Supabase.instance.client.from('purchase_returns').insert({
        'id': retId,
        'org_id': orgId,
        'branch_id': branchId,
        'voucher_number': voucherNum,
        'voucher_date': DateFormat('yyyy-MM-dd').format(DateTime.now()),
        'supplier_id': picked['id'],   // null for walk-in
        'subtotal': 0, 'discount_total': 0, 'grand_total': 0,
        'status': 'draft',
        'is_locked': false,
        'created_by': userId,
      });
      await _logAudit(retId, 'created', 'Voucher $voucherNum created');

      _showSnack('$voucherNum created — add items below');
      await _loadList();
      _loadDetail(retId);
    } catch (e) {
      setState(() => _detailLoading = false);
      _showSnack(friendlyError('That did not save', e));
    }
  }

  // ── Inline item add ────────────────────────────────────────────────────────
  Future<void> _addItem() async {
    if (_addProductId == null || _addUomId == null) { _showSnack('Select product and UOM'); return; }
    if (_items.any((i) => i['product_id'] == _addProductId)) {
      _showSnack('Already added — delete the existing row to change qty');
      return;
    }
    final qty = double.tryParse(_addQtyCtrl.text.trim()) ?? 0;
    if (qty <= 0) { _showSnack('Qty must be > 0'); return; }

    final prod = _products.firstWhere((p) => p['id'] == _addProductId, orElse: () => {});
    final uom  = _uoms.firstWhere((u) => u['id'] == _addUomId, orElse: () => {});

    // Can't return what isn't in stock — block zero / insufficient balance.
    final chkBranch = (_detail['branch_id'] as String?) ?? _branchId;
    final chkOrg = _orgId;
    if (chkOrg != null && chkBranch != null) {
      try {
        final stock = await Supabase.instance.client.from('inventory_stock')
            .select('quantity').eq('org_id', chkOrg).eq('product_id', _addProductId!)
            .eq('branch_id', chkBranch).maybeSingle();
        final available = (stock?['quantity'] as num?)?.toDouble() ?? 0;
        if (_allowShortStock) {
          // Allowed by Admin Settings — just let the user know.
          if (qty > available) {
            _showSnack('Note: only ${available.toStringAsFixed(available % 1 == 0 ? 0 : 2)} in stock — '
                'saving this return will take the stock below zero');
          }
        } else {
        if (available <= 0) {
          _showSnack('${prod['name'] ?? 'This product'} has no stock at this branch — cannot return');
          return;
        }
        if (qty > available) {
          _showSnack('Only ${available.toStringAsFixed(available % 1 == 0 ? 0 : 2)} in stock — cannot return $qty');
          return;
        }
        }
      } catch (_) {}
    }

    final itemId = 'pri_${DateTime.now().microsecondsSinceEpoch}';
    final cost = (prod['cost_price'] as num?)?.toDouble() ?? 0;
    final lineTotal = qty * cost;

    try {
      await Supabase.instance.client.from('purchase_return_items').insert({
        'id': itemId,
        'return_id': _detail['id'],
        'product_id': _addProductId,
        'uom_id': _addUomId,
        'quantity': qty,
        'unit_price': cost,
        'discount': 0,
        'line_total': lineTotal,
      });
      setState(() {
        _items.add({
          'id': itemId,
          'return_id': _detail['id'],
          'product_id': _addProductId,
          'uom_id': _addUomId,
          'quantity': qty,
          'unit_price': cost,
          'discount': 0,
          'line_total': lineTotal,
          'products': {'name': prod['name'], 'sku': prod['sku']},
          'uoms': {'abbreviation': uom['abbreviation']},
        });
        _addProductId = null; _addUomId = null;
        _addQtyCtrl.text = '1';
        _addRowKey++; // reset the searchable picker field
      });
      await _recalcTotals();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _deleteItem(String itemId) async {
    try {
      await Supabase.instance.client.from('purchase_return_items').delete().eq('id', itemId);
      setState(() => _items.removeWhere((i) => i['id'] == itemId));
      await _recalcTotals();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _recalcTotals() async {
    double subtotal = 0, discount = 0;
    for (final it in _items) {
      final qty   = (it['quantity'] as num?)?.toDouble() ?? 0;
      final price = (it['unit_price'] as num?)?.toDouble() ?? 0;
      final disc  = (it['discount'] as num?)?.toDouble() ?? 0;
      subtotal += qty * price;
      discount += qty * price * (disc / 100);
    }
    final grand = subtotal - discount;
    try {
      await Supabase.instance.client.from('purchase_returns').update({
        'subtotal': subtotal, 'discount_total': discount, 'grand_total': grand,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      setState(() {
        _detail['subtotal'] = subtotal;
        _detail['discount_total'] = discount;
        _detail['grand_total'] = grand;
      });
      // Refresh the list-side total quickly without a full reload
      final idx = _returns.indexWhere((r) => r['id'] == _detail['id']);
      if (idx >= 0) setState(() => _returns[idx]['grand_total'] = grand);
    } catch (_) {}
  }

  // Stock posting now lives in atomic DB functions (save_purchase_return /
  // reverse_purchase_return / delete_purchase_return) — one transaction each,
  // status-guarded so retries and double-clicks cannot double-post.

  Future<void> _toggleLock() async {
    final newLocked = !_isLocked;
    final isSaved = (_detail['status'] as String? ?? '') == 'saved';
    try {
      if (!newLocked && isSaved) {
        // Atomic: reverses the stock and reverts to draft in ONE transaction.
        await Supabase.instance.client.rpc('reverse_purchase_return', params: {
          'p_id': _detail['id'],
          'p_user_id': ref.read(currentUserProvider)?.id,
        });
        _showSnack('Unlocked — reverted to draft, stock restored');
      } else {
        await Supabase.instance.client.from('purchase_returns').update({
          'is_locked': newLocked,
          'locked_by': newLocked ? ref.read(currentUserProvider)?.id : null,
          'locked_at': newLocked ? DateTime.now().toUtc().toIso8601String() : null,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        }).eq('id', _detail['id']);
        await _logAudit(_detail['id'] as String, newLocked ? 'locked' : 'unlocked', null);
        _showSnack(newLocked ? 'Locked' : 'Unlocked');
      }
      _loadDetail(_detail['id'] as String);
      _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  // Returns the name of the first line whose qty exceeds current branch stock, else null.
  Future<String?> _insufficientItem() async {
    final orgId = _orgId;
    final branchId = (_detail['branch_id'] as String?) ?? _branchId;
    if (orgId == null || branchId == null) return null;
    for (final it in _items) {
      final pid = it['product_id'] as String;
      final qty = (it['quantity'] as num?)?.toDouble() ?? 0;
      final stock = await Supabase.instance.client.from('inventory_stock')
          .select('quantity').eq('org_id', orgId).eq('product_id', pid).eq('branch_id', branchId).maybeSingle();
      final available = (stock?['quantity'] as num?)?.toDouble() ?? 0;
      if (qty > available) return (it['products']?['name'] as String?) ?? 'an item';
    }
    return null;
  }

  Future<void> _saveNote() async {
    if (_items.isEmpty) { _showSnack('Add at least one item before saving'); return; }
    await _saveRemarks(quiet: true); // typed remarks are kept with the note
    final bad = await _insufficientItem();
    if (bad != null) {
      if (!_allowShortStock) { _showSnack('Cannot save — "$bad" exceeds available stock at this branch'); return; }
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Not enough stock'),
          content: Text('"$bad" is more than the stock at this branch. Saving will take its stock below zero. Save anyway?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Go back')),
            ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save anyway')),
          ],
        ),
      );
      if (go != true) return;
    }
    try {
      // Atomic + idempotent: the DB function claims the draft (status guard),
      // re-checks stock, posts movements + stock updates and the audit row in
      // ONE transaction. The financial side is posted later by the Return Invoice.
      await Supabase.instance.client.rpc('save_purchase_return', params: {
        'p_id': _detail['id'],
        'p_user_id': ref.read(currentUserProvider)?.id,
      });
      _showSnack('Saved — stock returned to supplier');
      _loadDetail(_detail['id'] as String);
      _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _generateInvoice() async {
    final orgId = _orgId; final branchId = _branchId;
    if (orgId == null || branchId == null) { _showSnack('Select a branch first'); return; }
    if (_items.isEmpty) { _showSnack('No items to invoice'); return; }

    // Check if a PRI already exists for this PRN
    try {
      final existing = await Supabase.instance.client.from('purchase_return_invoices')
          .select('id, voucher_number').eq('prn_id', _detail['id'] as String);
      if ((existing as List).isNotEmpty) {
        _showSnack('Invoice ${existing.first['voucher_number']} already exists — open it in Purchase Return Invoices');
        return;
      }
    } catch (_) {}

    final confirm = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Generate Purchase Return Invoice?'),
      content: const Text('A draft invoice will be created. You can set prices and then Issue it to post to the ledger.'),
      actions: [
        TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Generate')),
      ],
    ));
    if (confirm != true) return;

    final prnId = _detail['id'] as String;
    final userId = ref.read(currentUserProvider)?.id;
    try {
      final year = DateTime.now().year;
      final nextNum = await Supabase.instance.client.rpc('next_voucher_number',
          params: {'p_org_id': orgId, 'p_branch_id': branchId, 'p_type': 'PRI', 'p_year': year});
      final voucherNum = '${await VoucherPrefix.of(orgId)}PRI-$year-${nextNum.toString().padLeft(4, '0')}';
      final invId = 'prv_${DateTime.now().millisecondsSinceEpoch}';

      await Supabase.instance.client.from('purchase_return_invoices').insert({
        'id': invId,
        'org_id': orgId,
        'branch_id': branchId,
        'voucher_number': voucherNum,
        'voucher_date': DateFormat('yyyy-MM-dd').format(DateTime.now()),
        'prn_id': prnId,
        'supplier_id': _detail['supplier_id'],
        'subtotal': 0, 'discount_total': 0, 'grand_total': 0,
        'status': 'draft',
        'is_locked': false,
        'created_by': userId,
      });

      // Prefill PRI price from each product's cost_price (still editable before Issue).
      final pids = <String>{ for (final si in _items) si['product_id'] as String };
      final Map<String, double> costMap = {};
      if (pids.isNotEmpty) {
        final prods = await Supabase.instance.client.from('products').select('id,cost_price').inFilter('id', pids.toList());
        for (final p in (prods as List)) { costMap[p['id'] as String] = (p['cost_price'] as num?)?.toDouble() ?? 0; }
      }
      double seedSubtotal = 0;
      for (final si in _items) {
        final pid = si['product_id'] as String;
        final qty = (si['quantity'] as num?)?.toDouble() ?? 0;
        final price = costMap[pid] ?? 0;
        final lt = qty * price;
        seedSubtotal += lt;
        await Supabase.instance.client.from('purchase_return_invoice_items').insert({
          'id': 'prvi_${DateTime.now().microsecondsSinceEpoch}_${pid.substring(0, 4)}',
          'voucher_id': invId,
          'prn_item_id': si['id'],
          'product_id': pid,
          'uom_id': si['uom_id'],
          'quantity': si['quantity'],
          'unit_price': price,
          'discount': 0,
          'line_total': lt,
        });
      }
      if (seedSubtotal > 0) {
        await Supabase.instance.client.from('purchase_return_invoices').update({
          'subtotal': seedSubtotal, 'discount_total': 0, 'grand_total': seedSubtotal,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        }).eq('id', invId);
      }

      await _logAudit(prnId, 'invoiced', 'Draft invoice $voucherNum created');
      _showSnack('$voucherNum created as draft — set prices in Purchase Return Invoices tab');
      _loadDetail(prnId);
      _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _void() async {
    if (!_canDelete) return;
    final reason = await askVoidReason(context,
        docLabel: 'Purchase Return Note', number: '${_detail['voucher_number'] ?? ''}',
        effect: 'The returned stock is put back into inventory. Any return invoice for this note must be voided first.');
    if (reason == null) return;
    final id = _detail['id'] as String;
    final err = await runVoidRpc('void_purchase_return', id, ref.read(currentUserProvider)?.id, reason);
    if (err != null) { _showSnack(err); return; }
    _showSnack('Return note voided — stock put back');
    await _loadList();
    await _loadDetail(id);
  }

  Future<void> _delete() async {
    if (!_canDelete) return;
    // Cascade check: no PRV should reference this PRN
    try {
      final vchs = await Supabase.instance.client.from('purchase_return_invoices')
          .select('id, voucher_number').eq('prn_id', _detail['id']);
      if ((vchs as List).isNotEmpty) {
        _showSnack('Cannot delete: voucher ${vchs.first['voucher_number']} exists. Delete the voucher first.');
        return;
      }
    } catch (e) { _showSnack(friendlyError('Could not check', e)); return; }

    final confirm = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Delete draft Purchase Return Note?'),
      content: Text('Delete draft ${_detail['voucher_number']}? No stock has moved yet.'),
      actions: [
        TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger),
            onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Delete')),
      ],
    ));
    if (confirm != true) return;
    try {
      // Atomic: reverses stock (if saved), writes the audit row, and deletes
      // the note + items in ONE transaction. Re-checks the PRI block server-side.
      await Supabase.instance.client.rpc('delete_purchase_return', params: {
        'p_id': _detail['id'],
        'p_user_id': ref.read(currentUserProvider)?.id,
      });
      _showSnack('Deleted');
      setState(() { _selectedId = null; _detail = {}; _items = []; });
      await _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _print() async {
    final user = ref.read(currentUserProvider);
    // PRN is a qty-only note — prices/totals are set at the PRI stage.
    final lines = _items.map((it) => VoucherLine(
      product: it['products']?['name'] as String? ?? '-',
      sku: it['products']?['sku'] as String?,
      uom: it['uoms']?['abbreviation'] as String?,
      qty: (it['quantity'] as num?)?.toDouble() ?? 0,
      // unitPrice / lineTotal intentionally null → PDF hides price columns & totals
    )).toList();
    final date = _detail['voucher_date'] != null
        ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : null;
    final createdAt = _detail['created_at'] != null
        ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(_detail['created_at'] as String).toLocal()) : null;
    final sup = _detail['suppliers'] as Map?;
    await VoucherPdf.printVoucher(
      watermark: VoucherPdf.docMark(_detail),
      voucherNumber: _detail['voucher_number'] as String? ?? '-',
      voucherTypeLabel: 'Purchase Return Note',
      orgName: user?.orgName ?? 'Opstation',
      branchName: _detail['branches']?['name'] as String?,
      date: date,
      customerOrSupplier: sup?['name'] as String? ?? 'Cash Supplier',
      customerAddress: sup?['address'] as String?,
      customerContact: sup?['contact_person'] as String?,
      customerPhone: (sup?['contact_number'] ?? sup?['phone']) as String?,
      salespersonName: _meta.salespersonName,
      remarks: _remarksForPrint,
      lines: lines,
      // No financial totals for PRN (qty-only note)
      preparedBy: _meta.preparedBy,
      createdAt: createdAt,
      footerNote: _meta.footerNote,
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(selectedBranchProvider, (_, __) {
      _selectedId = null; _detail = {}; _items = []; _loadList();
    });
    return Container(
      color: AppTheme.background,
      child: CollapsibleListPane(
        paneWidth: 360,
        detailActive: _selectedId != null,
        onBack: () => setState(() { _selectedId = null; _detail = {}; _items = []; }),
        listChild: _buildList(),
        detailChild: _selectedId == null
            ? const Center(child: Text('Select or create a Purchase Return Note',
                style: TextStyle(fontSize: 16, color: AppTheme.textSecondary)))
            : _buildDetail(),
      ),
    );
  }

  Widget _buildList() {
    final q = _search.toLowerCase().trim();
    final filtered = _returns.where((r) {
      final matchSearch = matchesQuery(
          '${r['voucher_number'] ?? ''} ${r['suppliers']?['name'] ?? ''}', q);
      final st = r['status'] as String? ?? 'draft';
      final matchStatus = _filter == 'all' || st == _filter;
      return matchSearch && matchStatus;
    }).toList();
    return Container(
      decoration: const BoxDecoration(border: Border(right: BorderSide(color: AppTheme.border))),
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 24, 20, 12),
          child: Row(children: [
            const Expanded(child: Text('Purchase Return Notes', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700))),
            IconButton(
              icon: const Icon(Icons.add_circle, color: AppTheme.primary, size: 32),
              onPressed: _createNew,
              tooltip: 'New PRN',
            ),
          ]),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: TextField(
            decoration: const InputDecoration(
              hintText: 'Search PRN / supplier…',
              prefixIcon: Icon(Icons.search, size: 18),
              isDense: true,
            ),
            onChanged: (v) => setState(() => _search = v),
          ),
        ),
        const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Wrap(spacing: 6, runSpacing: 6, children: [
            _PrnFilterTab(label: 'All', value: 'all', current: _filter, onTap: (v) => setState(() => _filter = v)),
            _PrnFilterTab(label: 'Draft', value: 'draft', current: _filter, onTap: (v) => setState(() => _filter = v)),
            _PrnFilterTab(label: 'Saved', value: 'saved', current: _filter, onTap: (v) => setState(() => _filter = v)),
            _PrnFilterTab(label: 'Invoiced', value: 'invoiced', current: _filter, onTap: (v) => setState(() => _filter = v)),
          ]),
        ),
        const SizedBox(height: 12),
        Expanded(
          child: _listLoading
              ? const Center(child: CircularProgressIndicator())
              : filtered.isEmpty
                  ? const Center(child: BranchEmptyHint('No PRNs yet.', style: TextStyle(color: AppTheme.textSecondary)))
                  : VoucherSortedList(items: filtered, builder: (vsRows) => ListView.separated(
                      itemCount: vsRows.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (_, i) {
                        final r = vsRows[i];
                        final selected = r['id'] == _selectedId;
                        return ListTile(
                          dense: true,
                          selected: selected,
                          selectedTileColor: AppTheme.primary.withOpacity(0.06),
                          title: Row(children: [
                            Expanded(child: Text(r['voucher_number'] as String? ?? '-',
                                style: TextStyle(fontWeight: FontWeight.w700, color: selected ? AppTheme.primary : null))),
                            if (r['is_voided'] == true) const VoidedPill() else _PrnStatusBadge(r['status'] as String? ?? 'draft'),
                          ]),
                          subtitle: Text(r['suppliers']?['name'] as String? ?? 'Cash Supplier',
                              style: const TextStyle(fontSize: 11)),
                          trailing: Text(
                            money(r['grand_total'] as num?),
                            style: const TextStyle(fontWeight: FontWeight.w600, color: AppTheme.primary),
                          ),
                          onTap: () => _loadDetail(r['id'] as String),
                        );
                      },
                    )),
        ),
      ]),
    );
  }

  Widget _buildDetail() {
    if (_detailLoading) return const Center(child: CircularProgressIndicator());
    final sup = _detail['suppliers'] as Map?;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      // Header
      Container(
        padding: EdgeInsets.fromLTRB(context.isMobile ? 14 : 24, 16, context.isMobile ? 12 : 24, 16),
        decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border))),
        child: AdaptiveHeaderRow(children: [
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(_detail['voucher_number'] as String? ?? '-',
                style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
            const Text('Purchase Return Note',
                style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, letterSpacing: 1.2)),
          ])),
          if (_isVoided)
            IconButton(icon: const Icon(Icons.print_outlined, color: AppTheme.textSecondary), tooltip: 'Print / PDF', onPressed: _print)
          else ...[
            if (_isDraft && !_isLocked) ...[
              ElevatedButton.icon(
                icon: const Icon(Icons.check, size: 16),
                label: const Text('Save'),
                onPressed: _saveNote,
              ),
              const SizedBox(width: 8),
            ],
            if (!_isDraft && (_detail['status'] as String? ?? '') == 'saved') ...[
              ElevatedButton.icon(
                icon: const Icon(Icons.description, size: 16),
                label: const Text('Generate Return Invoice'),
                style: ElevatedButton.styleFrom(backgroundColor: AppTheme.success),
                onPressed: _generateInvoice,
              ),
              const SizedBox(width: 8),
            ],
            IconButton(
              icon: Icon(_isLocked ? Icons.lock_open : Icons.lock_outline,
                  color: _isLocked ? Colors.orange : AppTheme.textSecondary),
              tooltip: _isLocked ? 'Unlock' : 'Lock',
              onPressed: _toggleLock,
            ),
            IconButton(icon: const Icon(Icons.print_outlined, color: AppTheme.textSecondary), tooltip: 'Print / PDF', onPressed: _print),
            if (_canDelete) deleteOrVoidButton(draft: _isDraft, onDelete: _delete, onVoid: _void),
          ],
        ]),
      ),
      Expanded(
        child: SingleChildScrollView(
          padding: EdgeInsets.all(context.isMobile ? 12 : 24),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (_isVoided) VoidedBanner(_detail),
            // Supplier chip + dates
            Wrap(spacing: 12, runSpacing: 8, children: [
              _Chip(label: 'Supplier', value: sup?['name'] as String? ?? 'Cash Supplier'),
              _Chip(label: 'Date', value: _detail['voucher_date'] != null
                  ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : '-'),
              _Chip(label: 'Branch', value: _detail['branches']?['name'] as String? ?? '-'),
              _Chip(label: 'Status', value: (_detail['status'] as String? ?? 'draft')),
            ]),
            if (sup != null) _SupplierStrip(
              address: sup['address'] as String?,
              contact: sup['contact_person'] as String?,
              phone: (sup['contact_number'] ?? sup['phone']) as String?,
              preparedBy: _meta.preparedBy,
              createdAt: _detail['created_at'] != null
                  ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(_detail['created_at'] as String).toLocal())
                  : null,
            ),

            const SizedBox(height: 20),

            // Items table
            Container(
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
              child: Column(children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  decoration: const BoxDecoration(color: AppTheme.background, borderRadius: BorderRadius.vertical(top: Radius.circular(8))),
                  child: const Row(children: [
                    Expanded(flex: 5, child: Text('Product', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary))),
                    Expanded(flex: 2, child: Text('UOM', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary))),
                    Expanded(flex: 2, child: Text('Qty', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary), textAlign: TextAlign.right)),
                    SizedBox(width: 44),
                  ]),
                ),
                const Divider(height: 1),

                // Existing rows
                if (_items.isEmpty)
                  const Padding(padding: EdgeInsets.symmetric(vertical: 20),
                    child: Text('No items yet — add below.', style: TextStyle(color: AppTheme.textSecondary))),
                ..._items.map((it) {
                  final qty = (it['quantity'] as num?)?.toDouble() ?? 0;
                  return Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    child: Row(children: [
                      Expanded(flex: 5, child: Text(it['products']?['name'] as String? ?? '-', style: const TextStyle(fontSize: 13))),
                      Expanded(flex: 2, child: Text(it['uoms']?['abbreviation'] as String? ?? '-', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
                      Expanded(flex: 2, child: Text(qty.toStringAsFixed(qty % 1 == 0 ? 0 : 2), textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w600))),
                      SizedBox(width: 44, child: _canEdit
                          ? IconButton(
                              icon: const Icon(Icons.delete_outline, size: 18, color: AppTheme.danger),
                              tooltip: 'Remove',
                              onPressed: () => _deleteItem(it['id'] as String),
                            )
                          : null),
                    ]),
                  );
                }),

                // Inline add row
                if (_canEdit) ...[
                  const Divider(height: 1),
                  Container(
                    color: AppTheme.background,
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    child: Row(children: [
                      Expanded(flex: 5, child: Autocomplete<Map<String, dynamic>>(
                        key: ValueKey('prn_prodpick_$_addRowKey'),
                        displayStringForOption: (p) => '${p['name']}${p['sku'] != null ? " · ${p['sku']}" : ""}',
                        optionsBuilder: (TextEditingValue tev) {
                          final query = tev.text.toLowerCase().trim();
                          if (query.isEmpty) return _products.take(50);
                          return _products.where((p) =>
                            (p['name'] as String? ?? '').toLowerCase().contains(query) ||
                            (p['sku'] as String? ?? '').toLowerCase().contains(query)).take(50);
                        },
                        onSelected: (p) => setState(() {
                          _addProductId = p['id'] as String?;
                          _addUomId = p['base_uom_id'] as String?;
                        }),
                        fieldViewBuilder: (context, controller, focusNode, onFieldSubmitted) {
                          return TextField(
                            controller: controller,
                            focusNode: focusNode,
                            style: const TextStyle(fontSize: 12),
                            decoration: const InputDecoration(hintText: 'Search product…', prefixIcon: Icon(Icons.search, size: 16), isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6)),
                            onSubmitted: (_) => onFieldSubmitted(),
                          );
                        },
                      )),
                      Expanded(flex: 2, child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: DropdownButtonFormField<String>(
                          value: _addUomId,
                          isDense: true,
                          isExpanded: true,
                          decoration: const InputDecoration(hintText: 'UOM', isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 6, vertical: 6)),
                          items: _uoms.map((u) => DropdownMenuItem<String>(
                            value: u['id'] as String,
                            child: Text(u['abbreviation'] as String? ?? '', style: const TextStyle(fontSize: 12)),
                          )).toList(),
                          onChanged: (v) => setState(() => _addUomId = v),
                        ),
                      )),
                      Expanded(flex: 2, child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: TextField(controller: _addQtyCtrl,
                            decoration: const InputDecoration(hintText: 'Qty', isDense: true),
                            textAlign: TextAlign.right,
                            keyboardType: const TextInputType.numberWithOptions(decimal: true),
                            textInputAction: TextInputAction.done,
                            onSubmitted: (_) => _addItem()),
                      )),
                      SizedBox(width: 44, child: IconButton(
                        icon: const Icon(Icons.add_circle, color: AppTheme.primary),
                        tooltip: 'Add item',
                        onPressed: _addItem,
                      )),
                    ]),
                  ),
                ],
              ]),
            ),

            // Prices are set in the Purchase Return Invoice (PRI) — no totals at note stage.

            const SizedBox(height: 16),
            _remarksCard(),
            const SizedBox(height: 16),
            _AuditTrailWidget(voucherId: _selectedId ?? '', voucherType: 'PRN'),
          ]),
        ),
      ),
    ]);
  }

  Widget _totalRow(String label, double v, {bool bold = false, Color? color}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
        Text(label, style: TextStyle(color: color ?? AppTheme.textSecondary, fontWeight: bold ? FontWeight.w700 : FontWeight.w500, fontSize: bold ? 14 : 12)),
        Text(money(v), style: TextStyle(color: color ?? (bold ? AppTheme.primary : null), fontWeight: bold ? FontWeight.w700 : FontWeight.w600, fontSize: bold ? 15 : 13)),
      ]),
    );
  }
}

// ─── Supplier Select Dialog ───────────────────────────────────────────────────
class _SupplierSelectDialog extends StatefulWidget {
  final List<Map<String, dynamic>> suppliers;
  const _SupplierSelectDialog({required this.suppliers});
  @override
  State<_SupplierSelectDialog> createState() => _SupplierSelectDialogState();
}

class _SupplierSelectDialogState extends State<_SupplierSelectDialog> {
  String _q = '';
  @override
  Widget build(BuildContext context) {
    final q = _q.toLowerCase().trim();
    final filtered = widget.suppliers.where((c) {
      return matchesQuery('${c['name'] ?? ''} ${c['code'] ?? ''}', q);
    }).toList();
    return AlertDialog(
      title: Text('Select Supplier  ·  ${widget.suppliers.length} total'),
      content: SizedBox(width: 480, height: 460, child: Column(children: [
        TextField(
          decoration: const InputDecoration(hintText: 'Search name / code', prefixIcon: Icon(Icons.search, size: 18), isDense: true),
          onChanged: (v) => setState(() => _q = v),
          autofocus: true,
        ),
        const SizedBox(height: 12),
        Expanded(
          child: filtered.isEmpty
              ? const Center(child: Text('No customers match.', style: TextStyle(color: AppTheme.textSecondary)))
              : ListView.separated(
                  itemCount: filtered.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (_, i) {
                    final c = filtered[i];
                    return ListTile(
                      dense: true,
                      title: Text(c['name'] as String? ?? '-', style: const TextStyle(fontWeight: FontWeight.w600)),
                      subtitle: c['code'] != null ? Text(c['code'] as String, style: const TextStyle(fontSize: 11)) : null,
                      onTap: () => Navigator.pop(context, c),
                    );
                  },
                ),
        ),
      ])),
      actions: [TextButton(onPressed: () => Navigator.pop(context, null), child: const Text('Cancel'))],
    );
  }
}

// ─── Supplier/Supplier Info Strip ────────────────────────────────────────────
class _SupplierStrip extends StatelessWidget {
  final String? address;
  final String? contact;
  final String? phone;
  final String? preparedBy;
  final String? createdAt;
  const _SupplierStrip({this.address, this.contact, this.phone, this.preparedBy, this.createdAt});
  @override
  Widget build(BuildContext context) {
    final tiles = <Widget>[];
    if (address != null && address!.trim().isNotEmpty) tiles.add(_tile(Icons.location_on_outlined, 'Address', address!));
    if (contact != null && contact!.isNotEmpty)        tiles.add(_tile(Icons.account_circle_outlined, 'Contact Person', contact!));
    if (phone != null && phone!.isNotEmpty)            tiles.add(_tile(Icons.phone_outlined, 'Phone', phone!));
    if (tiles.isEmpty && (preparedBy == null || preparedBy!.isEmpty)) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: AppTheme.background, border: Border.all(color: AppTheme.border), borderRadius: BorderRadius.circular(8)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (tiles.isNotEmpty) Wrap(spacing: 24, runSpacing: 8, children: tiles),
        if (preparedBy != null && preparedBy!.isNotEmpty) ...[
          if (tiles.isNotEmpty) const SizedBox(height: 10),
          Row(children: [
            const Icon(Icons.draw_outlined, size: 14, color: AppTheme.textSecondary),
            const SizedBox(width: 6),
            Text('Prepared by: ${preparedBy!}${createdAt != null ? "  ·  $createdAt" : ""}',
                style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary, fontStyle: FontStyle.italic)),
          ]),
        ],
      ]),
    );
  }
  Widget _tile(IconData icon, String label, String value) {
    return ConstrainedBox(constraints: const BoxConstraints(maxWidth: 320),
      child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon, size: 16, color: AppTheme.textSecondary),
        const SizedBox(width: 6),
        Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          Text(label, style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary, letterSpacing: 0.5)),
          Text(value, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500)),
        ]),
      ]),
    );
  }
}

class _Chip extends StatelessWidget {
  final String label;
  final String value;
  const _Chip({required this.label, required this.value});
  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(6), border: Border.all(color: AppTheme.border)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Text('$label: ', style: const TextStyle(color: AppTheme.textSecondary, fontSize: 11)),
        Text(value, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12)),
      ]),
    );
  }
}

class _PrnFilterTab extends StatelessWidget {
  final String label, value, current;
  final ValueChanged<String> onTap;
  const _PrnFilterTab({required this.label, required this.value, required this.current, required this.onTap});
  @override
  Widget build(BuildContext context) {
    final active = value == current;
    return GestureDetector(
      onTap: () => onTap(value),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(color: active ? AppTheme.primary : AppTheme.background, borderRadius: BorderRadius.circular(12), border: Border.all(color: active ? AppTheme.primary : AppTheme.border)),
        child: Text(label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: active ? Colors.white : AppTheme.textSecondary)),
      ),
    );
  }
}

class _PrnStatusBadge extends StatelessWidget {
  final String status;
  const _PrnStatusBadge(this.status);
  @override
  Widget build(BuildContext context) {
    Color bg, fg; String label;
    switch (status) {
      case 'saved':    bg = AppTheme.success.withOpacity(0.12); fg = AppTheme.success; label = 'Saved'; break;
      case 'invoiced': bg = Colors.purple.withOpacity(0.12);    fg = Colors.purple;    label = 'Invoiced'; break;
      default:         bg = Colors.orange.withOpacity(0.12);    fg = Colors.orange;    label = 'Draft';
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(4)),
      child: Text(label, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: fg)),
    );
  }
}

// ─── Audit Trail Widget (inline — mirrors PRI) ────────────────────────────────
class _AuditTrailWidget extends StatelessWidget {
  final String voucherId, voucherType;
  const _AuditTrailWidget({required this.voucherId, required this.voucherType});

  // Load the log WITHOUT a PostgREST users(name) embed. That embed needs a
  // declared FK from voucher_audit_log.performed_by -> users; when it isn't
  // present the request 400s, and the old `if (snap.hasError) shrink()` made
  // this whole panel silently disappear. We fetch the rows plainly and resolve
  // performer names in a second lookup, so a missing FK can never hide it.
  Future<List<Map<String, dynamic>>> _load() async {
    final sb = Supabase.instance.client;
    final rows = List<Map<String, dynamic>>.from(
      await sb
          .from('voucher_audit_log')
          .select('action, details, performed_by, performed_at')
          .eq('voucher_id', voucherId)
          .eq('voucher_type', voucherType)
          .order('performed_at', ascending: false)
          .limit(30),
    );
    final ids = rows
        .map((e) => e['performed_by'] as String?)
        .whereType<String>()
        .toSet()
        .toList();
    final names = <String, String>{};
    if (ids.isNotEmpty) {
      try {
        final us = await sb.from('users').select('id, name').inFilter('id', ids);
        for (final u in us as List) {
          names[u['id'] as String] = (u['name'] as String?) ?? '—';
        }
      } catch (_) {/* names are best-effort; never block the trail on them */}
    }
    for (final e in rows) {
      e['_by'] = names[e['performed_by'] as String?] ?? '—';
    }
    return rows;
  }

  @override
  Widget build(BuildContext context) {
    if (voucherId.isEmpty) return const SizedBox.shrink();
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: _load(),
      builder: (ctx, snap) {
        if (snap.connectionState == ConnectionState.waiting) {
          return const SizedBox.shrink();
        }
        if (snap.hasError) {
          // Surface failures instead of vanishing — this is exactly the case
          // that previously looked like "no audit trail at all".
          return Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
              child: Row(children: [
                const Icon(Icons.error_outline, size: 14, color: AppTheme.danger),
                const SizedBox(width: 8),
                Expanded(child: Text('Couldn\'t load audit trail: ${snap.error}', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary))),
              ]),
            ),
          );
        }
        final entries = snap.data ?? const <Map<String, dynamic>>[];
        if (entries.isEmpty) {
          return Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: const Color(0xFFE5E7EB))),
              child: const Row(children: [
                Icon(Icons.history, size: 14, color: Color(0xFF9CA3AF)),
                SizedBox(width: 8),
                Text('No activity logged yet', style: TextStyle(fontSize: 12, color: Color(0xFF9CA3AF))),
              ]),
            ),
          );
        }
        return Container(
          margin: const EdgeInsets.only(top: 4),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Audit Trail', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary, letterSpacing: 0.6)),
            const SizedBox(height: 8),
            ...entries.map((e) {
              final action = e['action'] as String? ?? '-';
              final ts = e['performed_at'] != null
                  ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(e['performed_at'] as String).toLocal())
                  : '';
              final by = e['_by'] as String? ?? '—';
              final details = e['details'] as String? ?? '';
              Color color;
              IconData icon;
              switch (action) {
                case 'created':  icon = Icons.add_circle_outline;   color = AppTheme.success; break;
                case 'saved':    icon = Icons.save_outlined;        color = AppTheme.primary; break;
                case 'invoiced': icon = Icons.receipt_long_outlined; color = AppTheme.success; break;
                case 'issued':   icon = Icons.check_circle_outline; color = AppTheme.success; break;
                case 'locked':   icon = Icons.lock_outline;         color = Colors.orange; break;
                case 'unlocked': icon = Icons.lock_open;            color = AppTheme.textSecondary; break;
                case 'deleted':
                case 'cancelled': icon = Icons.delete_outline;      color = AppTheme.danger; break;
                default:         icon = Icons.history;              color = AppTheme.textSecondary;
              }
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Icon(icon, size: 14, color: color),
                  const SizedBox(width: 8),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      Text(action, style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12, color: color)),
                      const SizedBox(width: 8),
                      Text('by $by', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                      const Spacer(),
                      Text(ts, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                    ]),
                    if (details.isNotEmpty) Text(details, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                  ])),
                ]),
              );
            }),
          ]),
        );
      },
    );
  }
}
