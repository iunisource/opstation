import 'dart:async';

import 'package:flutter/material.dart';
import '../../../core/widgets/saving_overlay.dart';
import '../../../core/utils/friendly_error.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:intl/intl.dart';
import 'package:go_router/go_router.dart';
import '../../../core/search/text_search.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/audit_label.dart';
import '../../../core/layout/main_layout.dart';
import '../../../core/layout/collapsible_list_pane.dart';
import '../../auth/auth_controller.dart';
import '../services/voucher_pdf.dart';
import '../services/voucher_meta.dart';
import '../services/batch_tracking.dart';
import '../services/grn_labels.dart';
import '../widgets/voucher_docs_panel.dart';
import '../widgets/voucher_remarks_panel.dart';
import '../widgets/void_flow.dart';
import 'package:opstation_web/core/widgets/branch_empty_hint.dart';
import 'package:opstation_web/core/widgets/voucher_sort.dart';
import '../../../core/format/time_format.dart';
import '../../../core/widgets/adaptive_header_row.dart';
import '../services/voucher_prefix.dart';
import '../widgets/remarks_field.dart';
import '../../../core/widgets/product_picker.dart';

/// GRN — Goods Receipt Note.
/// Acts like DO but in reverse: receives stock from supplier against a confirmed PO.
/// Items: Product | UOM | Ordered Qty (from PO) | Received Qty (editable in draft)
/// On "Confirm Receipt": stock added (+), PO qty_received updated, GRN auto-locked.
class ErpGrnScreen extends ConsumerStatefulWidget {
  const ErpGrnScreen({super.key, this.focusId});
  final String? focusId;
  @override
  ConsumerState<ErpGrnScreen> createState() => _ErpGrnScreenState();
}

class _ErpGrnScreenState extends ConsumerState<ErpGrnScreen> {
  List<Map<String, dynamic>> _grns = [];
  String? _selectedId;
  Map<String, dynamic> _detail = {};
  List<Map<String, dynamic>> _linkedPis = []; // invoices raised on this GRN
  bool _adjustMode = false;  // editing a posted (received) GRN after unlock
  bool _adjustBusy = false;
  List<Map<String, dynamic>> _items = [];
  final _remarksCtrl = TextEditingController();
  // "Receive without PO" (per branch, Admin Settings): a GRN can start without a purchase order.
  bool _directOn = false;
  final _challanCtrl = TextEditingController();
  // Optional Vehicle Details (SQL 399) — shown on screen/print only when filled.
  final _drvNameCtrl = TextEditingController();
  final _drvContactCtrl = TextEditingController();
  final _vehicleNoCtrl = TextEditingController();
  bool _vehicleOpen = false;
  Map<String, TextEditingController> _receivedCtrl = {};
  // Autosave for draft received-qty edits — previously the value only saved on
  // Enter, so a typed 0 was silently lost on blur/navigation and the line
  // confirmed at its full defaulted quantity.
  final Map<String, Timer> _qtySaveDebounce = {};
  VoucherMeta _meta = VoucherMeta();
  bool _listLoading = true;
  bool _detailLoading = false;
  bool _datesEditable = false;
  bool _confirmBusy = false; // double-click guard for Confirm Receipt
  // Batch & warranty tracking (Admin Settings): tracked product id → product row.
  Map<String, Map<String, dynamic>> _btProducts = {};
  bool _labelsEnabled = false; // org toggle: Print labels button
  bool _superviseEnabled = false; // org toggle: docs + remarks + Supervise
  bool _superviseBusy = false;
  String _search = '';
  String _statusFilter = 'all';
  String _supFilter = 'all'; // supervision filter: all | yes | no (only when toggle on)

  @override
  void initState() { super.initState(); _loadList(); if (widget.focusId != null) _loadDetail(widget.focusId!); }

  // Pretty label for a GRN status string (handles legacy 'saved').
  String _prettyStatus(String? s) {
    switch (s) {
      case 'received': return 'Received';
      case 'partially_received': return 'Partially Received';
      case 'invoiced': return 'Invoiced';
      case 'saved': return 'Received';
      case 'draft': return 'Draft';
      default: return s ?? 'Draft';
    }
  }
  /// What is behind a GRN's status, from its lines: open (nothing received, stays open on the PO),
  /// short (received less than ordered) and excess (received more than ordered).
  ({int open, int short, int excess}) _lineCounts(Iterable<dynamic>? items) {
    var open = 0, short = 0, excess = 0;
    for (final it in items ?? const []) {
      final ord = ((it['qty_ordered'] as num?)?.toDouble()) ?? 0;
      final rcv = ((it['qty_received'] as num?)?.toDouble()) ?? 0;
      if (ord <= 0) { if (rcv > 0) excess++; continue; }
      if (rcv <= 0) { open++; } else if (rcv < ord) { short++; } else if (rcv > ord) { excess++; }
    }
    return (open: open, short: short, excess: excess);
  }

  /// "Partial · 1 line open", "Partial · short", "Received · excess" … (null = nothing more to say).
  String? _statusDetail(String status, Iterable<dynamic>? items) {
    if (items == null) return null;
    final c = _lineCounts(items);
    final parts = <String>[
      if (c.open > 0) '${c.open} line${c.open == 1 ? '' : 's'} open',
      if (c.short > 0) 'short',
      if (c.excess > 0) 'excess',
    ];
    if (status == 'partially_received') return parts.isEmpty ? null : 'Partial · ${parts.join(' · ')}';
    if (status == 'received' && c.excess > 0) return 'Received · excess';
    return null;
  }

  @override
  void dispose() {
    for (final t in _qtySaveDebounce.values) {
      t.cancel();
    }
    for (final c in _receivedCtrl.values) {
      c.dispose();
    }
    _remarksCtrl.dispose();
    _drvNameCtrl.dispose(); _drvContactCtrl.dispose(); _vehicleNoCtrl.dispose();
    super.dispose();
  }

  String? get _orgId => ref.read(currentUserProvider)?.orgId;
  String? get _branchId => ref.read(selectedBranchProvider)?['id'] as String?;
  bool get _isLocked => _detail['is_locked'] as bool? ?? false;
  // GRN status with the legacy 'saved' folded into 'received'.
  String get _grnStatus { final s = _detail['status'] as String? ?? 'draft'; return s == 'saved' ? 'received' : s; }
  // A GRN is "confirmed" once its receipt has moved stock (received / partial /
  // invoiced). It must never offer "Confirm Receipt" again — even if it is not
  // locked — otherwise confirm_grn rejects with "already confirmed (or is locked)".
  bool get _isConfirmed => _grnStatus != 'draft';
  bool get _isDraft  => !_isLocked && !_isConfirmed;
  // Once a GRN is saved/posted (not a draft and not being adjusted), lines that
  // received 0 are dropped from the read-only view and the printout — a zero
  // line carries nothing forward. While drafting or adjusting, every ordered
  // line stays visible so a quantity can still be entered.
  List<Map<String, dynamic>> get _visibleItems => (_isDraft || _adjustMode)
      ? _items
      : _items.where((it) => ((it['qty_received'] as num?)?.toDouble() ?? 0) > 0).toList();
  bool get _canDelete { final r = ref.read(currentUserProvider)?.role; return r == WebUserRole.masterAdmin || r == WebUserRole.admin; }
  bool get _canUnlock { final r = ref.read(currentUserProvider)?.role; return r == WebUserRole.masterAdmin || r == WebUserRole.admin; }
  bool get _isAdmin { final r = ref.read(currentUserProvider)?.role; return r == WebUserRole.masterAdmin || r == WebUserRole.admin; }
  bool get _isVoided => isVoidedRow(_detail);
  bool get _canEditDate => (_datesEditable || _isAdmin) && !_isLocked && !_isVoided;
  // A posted (received) GRN can be re-adjusted once an admin has UNLOCKED it —
  // as long as it hasn't been invoiced (an invoice already cleared GRNI, so a
  // change here would unbalance the books). Only admins can unlock, so the
  // unlock IS the permission: once unlocked, any user on this screen can
  // correct the quantities (not just the admin).
  bool get _canAdjust => _isConfirmed && !_isLocked && _linkedPis.isEmpty;

  void _showSnack(String m) { if (!mounted) return; ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating)); }

  Future<void> _pickDate() async {
    final cur = _detail['voucher_date'] != null ? DateTime.tryParse(_detail['voucher_date'] as String) : null;
    final picked = await showDatePicker(context: context, initialDate: cur ?? DateTime.now(),
        firstDate: DateTime(2020), lastDate: DateTime(2100));
    if (picked == null) return;
    final iso = DateFormat('yyyy-MM-dd').format(picked);
    try {
      await Supabase.instance.client.from('purchase_grns')
          .update({'voucher_date': iso, 'updated_at': DateTime.now().toUtc().toIso8601String()})
          .eq('id', _detail['id']);
      if (mounted) setState(() => _detail['voucher_date'] = iso);
      await _logAudit(_detail['id'] as String, 'date_changed',
          'Date: ${cur == null ? '—' : DateFormat('d MMM yyyy').format(cur)} → ${DateFormat('d MMM yyyy').format(picked)}');
      _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }


  void _initReceivedCtrls() {
    for (final c in _receivedCtrl.values) {
      c.dispose();
    }
    _receivedCtrl = {};
    for (final it in _items) {
      final id = it['id'] as String;
      final qty = (it['qty_received'] as num?)?.toStringAsFixed(2) ?? '0';
      _receivedCtrl[id] = TextEditingController(text: qty);
    }
  }

  Future<void> _loadList() async {
    final orgId = _orgId; final branchId = _branchId; if (orgId == null) return;
    setState(() => _listLoading = true);
    await _loadDirectSetting();
    // Keep the org toggle fresh so the list badge + supervision filter appear.
    try { final c = await Supabase.instance.client.from('app_config').select('value').eq('org_id', orgId).eq('key', 'org.grn_supervise_flow').maybeSingle(); _superviseEnabled = (c?['value'] as String?) == 'true'; } catch (_) {}
    try {
      var q = Supabase.instance.client.from('purchase_grns')
          .select('id,voucher_number,voucher_date,status,is_locked,is_voided,supplier_id,po_id,supervised_at,suppliers(name),purchase_orders(voucher_number),purchase_grn_items(qty_ordered,qty_received)')
          .eq('org_id', orgId);
      if (branchId != null) q = q.eq('branch_id', branchId);
      final r = await q.order('voucher_date', ascending: false).order('voucher_number', ascending: false).limit(2000);
      setState(() { _grns = List<Map<String, dynamic>>.from(r); _listLoading = false; });
    } catch (e) { _showSnack(friendlyError('Could not load', e)); setState(() => _listLoading = false); }
  }

  Future<void> _loadDetail(String id) async {
    setState(() { _detailLoading = true; _selectedId = id; });
    try {
      final client = Supabase.instance.client;
      final grn = await client.from('purchase_grns').select('*,suppliers(*),purchase_orders(voucher_number),branches(name)').eq('id', id).single();
      final items = await client.from('purchase_grn_items')
          .select('*,products(name,sku),uoms(abbreviation)').eq('grn_id', id);
      final meta = await VoucherMeta.fetch(orgId: _orgId ?? '', customerId: null, createdById: grn['created_by'] as String?);
      Map<String, Map<String, dynamic>> bt = {};
      if (await BatchTracking.isOn(_orgId)) {
        bt = await BatchTracking.trackedProducts(
            [for (final it in items as List) if (it['product_id'] is String) it['product_id'] as String]);
      }
      bool datesEd = false;
      try { final c = await client.from('app_config').select('value').eq('org_id', _orgId ?? '').eq('key', 'org.voucher_dates_editable').maybeSingle(); datesEd = (c?['value'] as String?) == 'true'; } catch (_) {}
      bool labelsEn = false;
      try { final c = await client.from('app_config').select('value').eq('org_id', _orgId ?? '').eq('key', 'org.grn_print_labels').maybeSingle(); labelsEn = (c?['value'] as String?) == 'true'; } catch (_) {}
      bool superviseEn = false;
      try { final c = await client.from('app_config').select('value').eq('org_id', _orgId ?? '').eq('key', 'org.grn_supervise_flow').maybeSingle(); superviseEn = (c?['value'] as String?) == 'true'; } catch (_) {}
      // Linked purchase invoice(s) — shown as a clickable chip when invoiced.
      List<Map<String, dynamic>> pis = [];
      try {
        final r = await client.from('purchase_invoices').select('id,voucher_number').eq('grn_id', id).not('is_voided', 'is', true);
        pis = List<Map<String, dynamic>>.from(r as List);
      } catch (_) {}
      setState(() {
        _detail = Map<String, dynamic>.from(grn);
        _items = List<Map<String, dynamic>>.from(items);
        _meta = meta; _detailLoading = false; _datesEditable = datesEd;
        _superviseEnabled = superviseEn;
        _labelsEnabled = labelsEn;
        _linkedPis = pis;
        _btProducts = bt;
        _remarksCtrl.text = (grn['remarks'] as String?) ?? '';
        _challanCtrl.text = (grn['challan_no'] as String?) ?? '';
        _drvNameCtrl.text = (grn['vehicle_driver_name'] as String?) ?? '';
        _drvContactCtrl.text = (grn['vehicle_driver_contact'] as String?) ?? '';
        _vehicleNoCtrl.text = (grn['vehicle_number'] as String?) ?? '';
        _vehicleOpen = _hasVehicle(grn);
        _initReceivedCtrls();
      });
    } catch (e) { _showSnack(friendlyError('Could not open this', e)); setState(() => _detailLoading = false); }
  }

  static String? _t(Object? v) { final x = '${v ?? ''}'.trim(); return x.isEmpty ? null : x; }
  bool _hasVehicle(Map m) =>
      _t(m['vehicle_driver_name']) != null || _t(m['vehicle_driver_contact']) != null || _t(m['vehicle_number']) != null;

  Future<void> _saveVehicle() async {
    final id = _selectedId;
    if (id == null) return;
    final data = {
      'vehicle_driver_name': _t(_drvNameCtrl.text),
      'vehicle_driver_contact': _t(_drvContactCtrl.text),
      'vehicle_number': _t(_vehicleNoCtrl.text),
    };
    try {
      await Supabase.instance.client.from('purchase_grns').update(data).eq('id', id);
      setState(() { _detail.addAll(data); });
      _showSnack('Vehicle details saved');
    } catch (e) { _showSnack(friendlyError('Could not save vehicle details', e)); }
  }

  Widget _vehicleSection() {
    if (!_vehicleOpen) {
      return Align(alignment: Alignment.centerLeft, child: TextButton.icon(
        onPressed: () => setState(() => _vehicleOpen = true),
        icon: const Icon(Icons.local_shipping_outlined, size: 16),
        label: const Text('Add vehicle details', style: TextStyle(fontSize: 12.5))));
    }
    InputDecoration dec(String l) => InputDecoration(isDense: true, border: const OutlineInputBorder(), labelText: l);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Icon(Icons.local_shipping_outlined, size: 16, color: AppTheme.textSecondary),
          const SizedBox(width: 6),
          const Text('Vehicle Details', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
          const SizedBox(width: 6),
          const Text('(optional)', style: TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
          const Spacer(),
          TextButton.icon(onPressed: _saveVehicle, icon: const Icon(Icons.save_outlined, size: 15), label: const Text('Save', style: TextStyle(fontSize: 12))),
        ]),
        const SizedBox(height: 6),
        LayoutBuilder(builder: (_, c) {
          final fields = [
            TextField(controller: _drvNameCtrl, decoration: dec('Driver name')),
            TextField(controller: _drvContactCtrl, keyboardType: TextInputType.phone, decoration: dec('Contact')),
            TextField(controller: _vehicleNoCtrl, textCapitalization: TextCapitalization.characters, decoration: dec('Vehicle #')),
          ];
          if (c.maxWidth < 560) {
            return Column(children: [for (final f in fields) Padding(padding: const EdgeInsets.only(bottom: 8), child: f)]);
          }
          return Row(children: [
            for (var i = 0; i < fields.length; i++) ...[
              if (i > 0) const SizedBox(width: 10),
              Expanded(child: fields[i]),
            ],
          ]);
        }),
      ]),
    );
  }

  /// Autosaved remark; invoices of this GRN that are still open follow it when the chain copies remarks.
  Future<void> _autoSaveRemarks(String? text) async {
    final id = _detail['id'] as String?;
    if (id == null) return;
    final db = Supabase.instance.client;
    await db.from('purchase_grns').update({'remarks': text}).eq('id', id);
    _detail['remarks'] = text ?? '';
    if (_detail['copy_remarks'] == true) {
      try { await db.from('purchase_invoices').update({'remarks': text}).eq('grn_id', id).eq('is_locked', false); } catch (_) {}
    }
  }

  Future<void> _saveRemarks() async {
    final id = _detail['id'] as String?;
    if (id == null) return;
    try {
      await Supabase.instance.client.from('purchase_grns').update({
        'remarks': _remarksCtrl.text.trim().isEmpty ? null : _remarksCtrl.text.trim(),
      }).eq('id', id);
      _detail['remarks'] = _remarksCtrl.text.trim();
      if (mounted) _showSnack('Remarks saved');
    } catch (e) { _showSnack(friendlyError('Could not save remarks', e)); }
  }

  Future<void> _logAudit(String id, String action, String? details) async {
    try {
      await Supabase.instance.client.from('voucher_audit_log').insert({
        'org_id': _orgId, 'voucher_id': id, 'voucher_type': 'GRN',
        'action': action, 'details': details, 'performed_by': ref.read(currentUserProvider)?.id,
      });
    } catch (e) { print('[Audit GRN] $e'); }
  }

  Future<bool> _isPoApprovalRequired(String orgId) async {
    try {
      final r = await Supabase.instance.client.from('app_config')
          .select('value').eq('org_id', orgId).eq('key', 'org.po_approval_required').maybeSingle();
      return (r?['value'] as String?) == 'true';
    } catch (_) { return false; }
  }

  Future<void> _createNew() async {
    final orgId = _orgId; final branchId = _branchId;
    if (orgId == null || branchId == null) { _showSnack('Select a branch first'); return; }
    if (_directOn) {
      final how = await showDialog<String>(context: context, builder: (ctx) => SimpleDialog(
        title: const Text('New GRN'),
        children: [
          SimpleDialogOption(onPressed: () => Navigator.pop(ctx, 'po'),
              child: const ListTile(dense: true, leading: Icon(Icons.assignment_outlined), title: Text('From a purchase order'), subtitle: Text('Receive against an open PO'))),
          SimpleDialogOption(onPressed: () => Navigator.pop(ctx, 'direct'),
              child: const ListTile(dense: true, leading: Icon(Icons.local_shipping_outlined), title: Text('Without a PO'), subtitle: Text('Pick the supplier and add products yourself'))),
        ],
      ));
      if (how == null) return;
      if (how == 'direct') { await _createDirect(); return; }
    }
    // Fetch confirmed POs not yet fully received
    try {
      final approvalRequired = await _isPoApprovalRequired(orgId);
      var poQuery = Supabase.instance.client.from('purchase_orders')
          .select('id,voucher_number,voucher_date,supplier_id,remarks,copy_remarks,suppliers(name)')
          .eq('org_id', orgId).eq('branch_id', branchId)
          .inFilter('status', ['ordered', 'partially_received'])
          .filter('voided_at', 'is', null);
      if (approvalRequired) poQuery = poQuery.not('approved_at', 'is', null);
      final pos = await poQuery.order('voucher_date', ascending: false);
      var available = List<Map<String, dynamic>>.from(pos as List);
      // Hide POs that already have an open (draft) GRN — one open receipt per PO at a time.
      // A PO reappears (with remaining qty) once that GRN's receipt is confirmed, or if the draft is deleted.
      if (available.isNotEmpty) {
        final draftGrns = await Supabase.instance.client.from('purchase_grns')
            .select('po_id')
            .eq('org_id', orgId).eq('branch_id', branchId)
            .eq('status', 'draft');
        final blocked = <String>{
          for (final g in (draftGrns as List)) if (g['po_id'] != null) g['po_id'] as String
        };
        if (blocked.isNotEmpty) {
          available = available.where((p) => !blocked.contains(p['id'] as String)).toList();
        }
      }
      if (available.isEmpty) { _showSnack('No POs open for a new GRN (all received, or pending an unconfirmed GRN).'); return; }
      final picked = await showDialog<Map<String, dynamic>?>(context: context,
          builder: (_) => _PoPickerDialog(pos: available));
      if (picked == null) return;
      await _createGrnFromPo(picked);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _createGrnFromPo(Map<String, dynamic> po) async {
    final orgId = _orgId; final branchId = _branchId;
    if (orgId == null || branchId == null) return;
    setState(() => _detailLoading = true);
    SavingOverlay.show(context, label: 'Creating…');
    try {
      // Check existing GRN for this PO (allow multiple GRNs for partial)
      final poId = po['id'] as String;
      final poItems = await Supabase.instance.client.from('purchase_order_items')
          .select('*,products(name,sku),uoms(abbreviation)').eq('purchase_order_id', poId);
      if ((poItems as List).isEmpty) { setState(() => _detailLoading = false); _showSnack('PO has no items'); return; }
      final year = DateTime.now().year;
      final nextNum = await Supabase.instance.client.rpc('next_voucher_number', params: {'p_org_id': orgId, 'p_branch_id': branchId, 'p_type': 'GRN', 'p_year': year});
      final vNum = '${await VoucherPrefix.of(orgId)}GRN-$year-${nextNum.toString().padLeft(4, '0')}';
      final grnId = 'grn_${DateTime.now().millisecondsSinceEpoch}';
      await Supabase.instance.client.from('purchase_grns').insert({
        'id': grnId, 'org_id': orgId, 'branch_id': branchId,
        'voucher_number': vNum, 'voucher_date': DateFormat('yyyy-MM-dd').format(DateTime.now()),
        'po_id': poId, 'supplier_id': po['supplier_id'],
        'status': 'draft', 'is_locked': false,
        // Carry the PO remark forward only when the PO opted in; the flag rides
        // along so the PI can decide the same way.
        'remarks': (po['copy_remarks'] == true) ? po['remarks'] : null,
        'copy_remarks': po['copy_remarks'] == true,
        'created_by': ref.read(currentUserProvider)?.id,
      });
      final grniRows = <Map<String, dynamic>>[];
      var seq = 0;
      for (final item in poItems) {
        final pid = item['id'] as String;
        final ordered  = (item['quantity_ordered'] as num?)?.toDouble() ?? 0;
        final alreadyReceived = (item['quantity_received'] as num?)?.toDouble() ?? 0;
        final remaining = ordered - alreadyReceived;
        if (remaining <= 0) continue;  // already fully received — skip
        grniRows.add({
          'id': 'grni_${DateTime.now().microsecondsSinceEpoch}_${seq++}',
          'grn_id': grnId, 'po_item_id': pid,
          'product_id': item['product_id'], 'uom_id': item['uom_id'],
          'qty_ordered': remaining, 'qty_received': remaining,  // both = remaining unfulfilled qty
        });
      }
      // Batched: one insert for all GRN lines instead of one per line.
      if (grniRows.isNotEmpty) {
        await Supabase.instance.client.from('purchase_grn_items').insert(grniRows);
      }
      await _logAudit(grnId, 'created', 'GRN $vNum from PO ${po['voucher_number']}');
      _showSnack('$vNum created — adjust received qtys then confirm');
      await _loadList();
      _loadDetail(grnId);
    } catch (e) { setState(() => _detailLoading = false); _showSnack(friendlyError('That did not save', e)); }
    finally { SavingOverlay.hide(); }
  }

  Future<void> _loadDirectSetting() async {
    final orgId = _orgId; final branchId = _branchId;
    if (orgId == null || branchId == null) { _directOn = false; return; }
    try {
      final r = await Supabase.instance.client.from('app_config').select('value')
          .eq('org_id', orgId).eq('key', 'org.grn_direct').eq('branch_id', branchId).maybeSingle();
      _directOn = (r?['value'] as String?) == 'true';
    } catch (_) { _directOn = false; }
  }

  /// A GRN with no purchase order: supplier first, then products are added on the GRN itself.
  Future<void> _createDirect() async {
    final orgId = _orgId; final branchId = _branchId;
    if (orgId == null || branchId == null) return;
    try {
      final client = Supabase.instance.client;
      final sup = <Map<String, dynamic>>[];
      var off = 0;
      while (true) {
        final p = await client.from('suppliers').select('id,name').eq('org_id', orgId).order('name').range(off, off + 999);
        sup.addAll(List<Map<String, dynamic>>.from(p));
        if (p.length < 1000) break;
        off += 1000;
      }
      if (sup.isEmpty) { _showSnack('No suppliers yet. Add a supplier first.'); return; }
      if (!mounted) return;
      final picked = await showDialog<Map<String, dynamic>?>(context: context, builder: (_) => _GrnSupplierPickDialog(suppliers: sup));
      if (picked == null) return;
      setState(() => _detailLoading = true);
      SavingOverlay.show(context, label: 'Creating…');
      final year = DateTime.now().year;
      final nextNum = await client.rpc('next_voucher_number', params: {'p_org_id': orgId, 'p_branch_id': branchId, 'p_type': 'GRN', 'p_year': year});
      final vNum = '${await VoucherPrefix.of(orgId)}GRN-$year-${nextNum.toString().padLeft(4, '0')}';
      final grnId = 'grn_${DateTime.now().millisecondsSinceEpoch}';
      await client.from('purchase_grns').insert({
        'id': grnId, 'org_id': orgId, 'branch_id': branchId,
        'voucher_number': vNum, 'voucher_date': DateFormat('yyyy-MM-dd').format(DateTime.now()),
        'po_id': null, 'supplier_id': picked['id'],
        'status': 'draft', 'is_locked': false,
        'created_by': ref.read(currentUserProvider)?.id,
      });
      await _logAudit(grnId, 'created', 'GRN $vNum created without a PO (${picked['name'] ?? ''})');
      _showSnack('$vNum created. Add the products received, then confirm.');
      await _loadList();
      _loadDetail(grnId);
    } catch (e) { setState(() => _detailLoading = false); _showSnack(friendlyError('That did not save', e)); }
    finally { SavingOverlay.hide(); }
  }

  bool get _isDirect => _detail['po_id'] == null && _detail.isNotEmpty;

  Future<void> _addDirectLine() async {
    final orgId = _orgId; final gid = _detail['id'] as String?;
    if (orgId == null || gid == null) return;
    try {
      final client = Supabase.instance.client;
      final prods = <Map<String, dynamic>>[];
      var off = 0;
      while (true) {
        final p = await client.from('products').select('id,name,sku,base_uom_id')
            .eq('org_id', orgId).neq('is_active', false).order('name').range(off, off + 999);
        prods.addAll(List<Map<String, dynamic>>.from(p));
        if (p.length < 1000) break;
        off += 1000;
      }
      if (!mounted) return;
      final p = await pickProduct(context, prods, title: 'Add product received');
      if (p == null || p.isEmpty) return;
      if (_items.any((i) => i['product_id'] == p['id'])) { _showSnack('Already on this GRN'); return; }
      final qtyCtrl = TextEditingController(text: '1');
      final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
        title: Text('${p['name']}'),
        content: TextField(controller: qtyCtrl, autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(labelText: 'Quantity received', isDense: true),
            onSubmitted: (_) => Navigator.pop(ctx, true)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Add')),
        ],
      ));
      final qty = double.tryParse(qtyCtrl.text.trim()) ?? 0;
      if (ok != true) return;
      if (qty <= 0) { _showSnack('Quantity must be more than 0'); return; }
      await client.from('purchase_grn_items').insert({
        'id': 'grni_${DateTime.now().microsecondsSinceEpoch}',
        'grn_id': gid, 'po_item_id': null,
        'product_id': p['id'], 'uom_id': p['base_uom_id'],
        'qty_ordered': 0, 'qty_received': qty,
      });
      await _logAudit(gid, 'edited', 'Added ${p['name']} x ${qty.toStringAsFixed(qty % 1 == 0 ? 0 : 2)}');
      await _loadDetail(gid);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _deleteDirectLine(Map<String, dynamic> it) async {
    try {
      await Supabase.instance.client.from('purchase_grn_items').delete().eq('id', it['id']);
      await _logAudit(_detail['id'] as String, 'edited', 'Removed ${it['products']?['name'] ?? 'item'}');
      await _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _saveChallan() async {
    final v = _challanCtrl.text.trim();
    try {
      await Supabase.instance.client.from('purchase_grns').update({'challan_no': v.isEmpty ? null : v}).eq('id', _detail['id']);
      setState(() => _detail['challan_no'] = v.isEmpty ? null : v);
      _showSnack('Saved');
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _saveReceivedQty(String itemId) async {
    final qty = double.tryParse(_receivedCtrl[itemId]?.text ?? '') ?? 0;
    final idx = _items.indexWhere((i) => i['id'] == itemId);
    final old = idx >= 0 ? ((_items[idx]['qty_received'] as num?)?.toDouble() ?? 0) : 0.0;
    if (idx >= 0 && old == qty) return; // no change — skip write + log
    try {
      await Supabase.instance.client.from('purchase_grn_items').update({'qty_received': qty}).eq('id', itemId);
      final pname = idx >= 0 ? (_items[idx]['products']?['name'] as String? ?? 'item') : 'item';
      setState(() {
        if (idx >= 0) _items[idx]['qty_received'] = qty;
      });
      await _logAudit(_detail['id'] as String, 'edited', '$pname received qty: ${old.toStringAsFixed(2)} -> ${qty.toStringAsFixed(2)}');
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  /// Batched equivalent of looping [_saveReceivedQty] over every line: one
  /// upsert for all changed lines + one audit insert, instead of ~2 round trips
  /// per line. Only changed lines are written.
  Future<void> _saveAllReceivedQty() async {
    final userId = ref.read(currentUserProvider)?.id;
    final updates = <Map<String, dynamic>>[];
    final audits = <Map<String, dynamic>>[];
    for (final row in _items) {
      final itemId = row['id'] as String;
      final qty = double.tryParse(_receivedCtrl[itemId]?.text ?? '') ?? 0;
      final old = (row['qty_received'] as num?)?.toDouble() ?? 0;
      if (old == qty) continue; // no change — skip write + log
      updates.add({'id': itemId, 'qty_received': qty});
      final pname = (row['products']?['name'] as String? ?? 'item');
      audits.add({
        'org_id': _orgId, 'voucher_id': _detail['id'], 'voucher_type': 'GRN',
        'action': 'edited',
        'details': '$pname received qty: ${old.toStringAsFixed(2)} -> ${qty.toStringAsFixed(2)}',
        'performed_by': userId,
      });
    }
    if (updates.isEmpty) return;
    SavingOverlay.show(context, label: 'Saving…');
    try {
      await Supabase.instance.client
          .from('purchase_grn_items')
          .upsert(updates, onConflict: 'id');
      setState(() {
        for (final u in updates) {
          final idx = _items.indexWhere((i) => i['id'] == u['id']);
          if (idx >= 0) _items[idx]['qty_received'] = u['qty_received'];
        }
      });
      if (audits.isNotEmpty) {
        try {
          await Supabase.instance.client.from('voucher_audit_log').insert(audits);
        } catch (_) {}
      }
    } catch (e) {
      _showSnack(friendlyError('That did not save', e));
    } finally {
      SavingOverlay.hide();
    }
  }

  void _enterAdjust() {
    _initReceivedCtrls(); // reset editors to current received quantities
    setState(() => _adjustMode = true);
  }

  void _cancelAdjust() {
    _initReceivedCtrls();
    setState(() => _adjustMode = false);
  }

  /// Save edits to a posted (received) GRN. Each changed line is sent to
  /// adjust_grn_received_qty, which posts the DELTA correction (stock, cost
  /// layer, GL and PO progress) so nothing drifts.
  Future<void> _saveAdjustments() async {
    if (_adjustBusy) return;
    final lines = <Map<String, dynamic>>[];
    for (final row in _items) {
      final id = row['id'] as String;
      final newQty = double.tryParse(_receivedCtrl[id]?.text ?? '');
      if (newQty == null) continue;
      final old = (row['qty_received'] as num?)?.toDouble() ?? 0;
      if (newQty == old) continue;
      lines.add({'item_id': id, 'qty': newQty});
    }
    if (lines.isEmpty) { setState(() => _adjustMode = false); return; }
    setState(() => _adjustBusy = true);
    SavingOverlay.show(context, label: 'Adjusting…');
    try {
      await Supabase.instance.client.rpc('adjust_grn_received_qty', params: {
        'p_grn_id': _detail['id'],
        'p_lines': lines,
        'p_user_id': ref.read(currentUserProvider)?.id,
      });
      _showSnack('Quantities adjusted — stock, cost and GL updated');
      setState(() => _adjustMode = false);
      _loadDetail(_detail['id'] as String);
      _loadList();
    } catch (e) {
      _showSnack(friendlyError('adjust the GRN', e));
    } finally {
      SavingOverlay.hide();
      if (mounted) setState(() => _adjustBusy = false);
    }
  }

  // ── Batch & warranty (tracked products only) ──────────────────────────────
  String _btBatchNo(Map it) {
    final b = '${it['batch_no'] ?? ''}'.trim();
    return b.isNotEmpty ? b : '${_detail['voucher_number'] ?? ''}';
  }

  DateTime? _btWarranty(Map it) {
    final w = DateTime.tryParse('${it['warranty_until'] ?? ''}');
    if (w != null) return w;
    final months = (_btProducts[it['product_id']]?['warranty_months'] as num?)?.toInt() ?? 0;
    final d = DateTime.tryParse('${_detail['voucher_date'] ?? ''}');
    if (months <= 0 || d == null) return null;
    return DateTime(d.year, d.month + months, d.day);
  }

  Widget _batchLine(Map<String, dynamic> it) {
    final w = _btWarranty(it);
    final canEdit = _detail['is_voided'] != true;
    return Padding(padding: const EdgeInsets.only(top: 3), child: InkWell(
      onTap: canEdit ? () => _editBatch(it) : null,
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.qr_code_2_outlined, size: 12, color: AppTheme.primary),
        const SizedBox(width: 4),
        Flexible(child: Text(
          'Batch ${_btBatchNo(it)}${w != null ? '  ·  Warranty till ${DateFormat('d MMM y').format(w)}' : ''}',
          style: const TextStyle(fontSize: 11, color: AppTheme.primary, fontWeight: FontWeight.w600),
          overflow: TextOverflow.ellipsis)),
        if (canEdit) ...[const SizedBox(width: 4), const Icon(Icons.edit_outlined, size: 11, color: AppTheme.primary)],
      ]),
    ));
  }

  Future<void> _editBatch(Map<String, dynamic> it) async {
    final batchCtrl = TextEditingController(text: _btBatchNo(it));
    DateTime? warranty = _btWarranty(it);
    final res = await showDialog<bool>(context: context, builder: (ctx) => StatefulBuilder(builder: (ctx, setS) => AlertDialog(
      title: Text('Batch · ${it['products']?['name'] ?? ''}'),
      content: SizedBox(width: 380, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        TextField(controller: batchCtrl, autofocus: true,
          decoration: const InputDecoration(labelText: 'Batch / lot number', isDense: true,
              helperText: 'Leave as the GRN number if the supplier gives none')),
        const SizedBox(height: 14),
        InkWell(
          onTap: () async {
            final d = await showDatePicker(context: ctx, initialDate: warranty ?? DateTime.now(),
                firstDate: DateTime(2000), lastDate: DateTime(2100));
            if (d != null) setS(() => warranty = d);
          },
          child: InputDecorator(
            decoration: InputDecoration(labelText: 'Supplier warranty until', isDense: true,
              suffixIcon: const Icon(Icons.event, size: 18)),
            child: Text(warranty == null ? 'Not set — tap to choose' : DateFormat('d MMM y').format(warranty!)),
          ),
        ),
      ])),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
      ],
    )));
    if (res != true) return;
    final b = batchCtrl.text.trim();
    final data = {
      'batch_no': (b.isEmpty || b == '${_detail['voucher_number'] ?? ''}') ? null : b,
      'warranty_until': warranty == null ? null : DateFormat('yyyy-MM-dd').format(warranty!),
    };
    try {
      await Supabase.instance.client.from('purchase_grn_items').update(data).eq('id', it['id']);
      setState(() { it['batch_no'] = data['batch_no']; it['warranty_until'] = data['warranty_until']; });
      _showSnack('Batch saved');
    } catch (e) {
      _showSnack(friendlyError('That did not save', e));
    }
  }

  Future<void> _confirmReceipt() async {
    if (_items.isEmpty) { _showSnack('No items to receive'); return; }
    // Summarise from the CURRENT editors (unsaved edits included) so the admin
    // sees exactly what will post: zero lines are skipped by confirm_grn and
    // stay open on the PO for a later GRN.
    int zeroLines = 0;
    for (final it in _items) {
      final id = it['id'] as String;
      final q = double.tryParse(_receivedCtrl[id]?.text ?? '') ??
          ((it['qty_received'] as num?)?.toDouble() ?? 0);
      if (q <= 0) zeroLines++;
    }
    final recvLines = _items.length - zeroLines;
    if (recvLines == 0) { _showSnack('All lines are zero — nothing to receive'); return; }
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Confirm Goods Receipt?'),
      content: Text(
          '$recvLines of ${_items.length} line${_items.length == 1 ? '' : 's'} will be received into stock.'
          '${zeroLines > 0 ? '\n\n$zeroLines line${zeroLines == 1 ? '' : 's'} with ZERO quantity will NOT be received — they stay open on the PO and can be received on a later GRN.' : ''}'
          '\n\nStock will be added to inventory and this GRN will be locked.'),
      actions: [TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Confirm'))],
    ));
    if (ok != true) return;
    // Save any pending received qty edits first (batched).
    await _saveAllReceivedQty();
    if (_confirmBusy) return;
    setState(() => _confirmBusy = true);
    SavingOverlay.show(context, label: 'Posting…');
    final grnId = _detail['id'] as String;
    try {
      // Atomic + idempotent: confirm_grn claims the GRN (status guard + lock),
      // then posts movements, stock, PO progress, PO status, GRN status and the
      // audit-log row in ONE transaction. Double-clicks / retries error cleanly.
      await Supabase.instance.client.rpc('confirm_grn', params: {
        'p_grn_id': grnId,
        'p_user_id': ref.read(currentUserProvider)?.id,
      });
      _showSnack('Receipt confirmed — stock added to inventory');
      _loadDetail(grnId); _loadList();
    } catch (e) {
      _showSnack(friendlyError('That did not save', e));
    } finally {
      SavingOverlay.hide();
      if (mounted) setState(() => _confirmBusy = false);
    }
  }

  Future<void> _toggleLock() async {
    if (!_isLocked && _items.isEmpty) { _showSnack('This voucher has no products. Add at least one product first.'); return; }
    if (_isLocked && !_canUnlock) { _showSnack('Only admins can unlock'); return; }
    // A draft GRN must be CONFIRMED, not locked: locking alone posts the cost
    // and the ledger but never adds the stock (GRN-2026-0137, Oct 2026).
    if (!_isLocked && !_isConfirmed) {
      await showDialog<void>(context: context, builder: (ctx) => AlertDialog(
        title: const Text('Confirm the receipt instead'),
        content: const Text('This GRN has not been received yet. Locking it would book the cost '
            'without adding the goods to stock.\n\nUse "Confirm Receipt" — it adds the stock, '
            'posts the cost and locks the GRN in one step.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(), child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () { Navigator.of(ctx, rootNavigator: true).pop(); _confirmReceipt(); },
            child: const Text('Confirm Receipt'),
          ),
        ],
      ));
      return;
    }
    final newLocked = !_isLocked;
    final userId = ref.read(currentUserProvider)?.id;
    try {
      await Supabase.instance.client.from('purchase_grns').update({
        'is_locked': newLocked, 'locked_by': newLocked ? userId : null,
        'locked_at': newLocked ? DateTime.now().toUtc().toIso8601String() : null,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, newLocked ? 'locked' : 'unlocked', null);
      _showSnack(newLocked ? 'Locked' : 'Unlocked');
      _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  // ── Supervision: a NON-BLOCKING admin review mark. Independent of posting —
  // the GRN confirms and moves stock regardless of whether it is supervised.
  Future<void> _supervise() async {
    if (!_isAdmin) { _showSnack('Only admins can supervise'); return; }
    if (_superviseBusy) return;
    setState(() => _superviseBusy = true);
    final userId = ref.read(currentUserProvider)?.id;
    final userName = ref.read(currentUserProvider)?.name;
    final now = DateTime.now().toUtc().toIso8601String();
    // Snapshot the supervisor's signature + org stamp so the printed GRN can
    // render them under "Supervised By" (same approach as the SI admin review).
    String? sigUrl; String? stampUrl;
    try { final u = await Supabase.instance.client.from('users').select('signature_url').eq('id', userId ?? '').maybeSingle(); sigUrl = u?['signature_url'] as String?; } catch (_) {}
    try { final s = await Supabase.instance.client.from('app_config').select('value').eq('org_id', _orgId ?? '').eq('key', 'org.stamp_url').maybeSingle(); stampUrl = s?['value'] as String?; } catch (_) {}
    try {
      await Supabase.instance.client.from('purchase_grns').update({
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
        // Patch the list row too so an active "Pending" supervision filter
        // drops this GRN instantly, without a reload.
        final idx = _grns.indexWhere((r) => r['id'] == _detail['id']);
        if (idx >= 0) _grns[idx]['supervised_at'] = now;
      });
      }
      ref.invalidate(grnSupervisePendingProvider);
      _showSnack('Marked as supervised');
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
    finally { if (mounted) setState(() => _superviseBusy = false); }
  }

  Future<void> _clearSupervision() async {
    if (!_isAdmin) return;
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Clear supervision?'),
      content: const Text('Remove the supervised mark on this GRN? This does not affect the receipt or stock.'),
      actions: [TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Clear'))],
    ));
    if (ok != true) return;
    try {
      await Supabase.instance.client.from('purchase_grns').update({
        'supervised_by': null, 'supervised_at': null,
        'supervised_by_name': null, 'supervised_signature_url': null, 'supervised_stamp_url': null,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'unsupervised', null);
      if (mounted) {
        setState(() {
        _detail['supervised_by'] = null; _detail['supervised_at'] = null;
        _detail['supervised_by_name'] = null; _detail['supervised_signature_url'] = null; _detail['supervised_stamp_url'] = null;
        final idx = _grns.indexWhere((r) => r['id'] == _detail['id']);
        if (idx >= 0) _grns[idx]['supervised_at'] = null;
      });
      }
      ref.invalidate(grnSupervisePendingProvider);
      _showSnack('Supervision cleared');
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _delete() async {
    if (!_canDelete && !_isDraft) return; // a draft can be deleted by any user on this screen
    try {
      final pis = await Supabase.instance.client.from('purchase_invoices').select('id,voucher_number').eq('grn_id', _detail['id'] as String);
      if ((pis as List).isNotEmpty) { _showSnack('Cannot delete: PI ${pis.first['voucher_number']} exists. Delete PI first.'); return; }
    } catch (e) { _showSnack(friendlyError('Could not check', e)); return; }
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Delete draft GRN?'),
      content: Text('Delete draft ${_detail['voucher_number']}? No stock has moved yet, so nothing needs reversing.'),
      actions: [TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger), onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Delete'))],
    ));
    if (ok != true) return;
    final grnId = _detail['id'] as String;
    try {
      // Atomic: reverses stock + PO progress (if confirmed), writes the audit
      // row, and deletes the GRN in ONE transaction. Errors cleanly if a PI
      // exists or the GRN is already gone.
      await Supabase.instance.client.rpc('delete_grn', params: {
        'p_grn_id': grnId,
        'p_user_id': ref.read(currentUserProvider)?.id,
      });
      _showSnack('Deleted');
      setState(() { _selectedId = null; _detail = {}; _items = []; });
      _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _void() async {
    if (!_canDelete) return;
    final reason = await askVoidReason(context,
        docLabel: 'GRN', number: '${_detail['voucher_number'] ?? ''}',
        effect: 'The received stock is taken back out, its cost layers and ledger entries are reversed, and the PO goes back to awaiting these goods.');
    if (reason == null) return;
    final id = _detail['id'] as String;
    SavingOverlay.show(context, label: 'Voiding…');
    final err = await runVoidRpc('void_purchase_grn', id, ref.read(currentUserProvider)?.id, reason);
    SavingOverlay.hide();
    if (err != null) { _showSnack(err); return; }
    _showSnack('GRN voided — stock and ledger reversed');
    _loadDetail(id);
    _loadList();
  }

  Future<void> _printLabels() async {
    final ids = {for (final it in _items) if (it['product_id'] is String) it['product_id'] as String};
    Map<String, Map<String, dynamic>> prods = {};
    try {
      final r = await Supabase.instance.client.from('products').select('id,name,sku,barcode,units_per_carton').inFilter('id', ids.toList());
      for (final p in r as List) { prods[p['id'] as String] = Map<String, dynamic>.from(p as Map); }
    } catch (e) { _showSnack(friendlyError('Could not load the products', e)); return; }
    final lines = <GrnLabelLine>[];
    for (final it in _items) {
      final pid = it['product_id'] as String?; if (pid == null) continue;
      final pr = prods[pid];
      final bc = '${pr?['barcode'] ?? ''}'.trim(); final sku = '${pr?['sku'] ?? it['products']?['sku'] ?? ''}'.trim();
      lines.add(GrnLabelLine(
        productId: pid,
        name: '${pr?['name'] ?? it['products']?['name'] ?? '-'}',
        code: bc.isNotEmpty ? bc : (sku.isNotEmpty ? sku : null),
        batch: _btProducts.containsKey(pid) ? _btBatchNo(it) : null,
        received: ((it['qty_received'] as num?)?.toDouble() ?? 0).floor(),
        packSize: (pr?['units_per_carton'] as num?)?.toInt() ?? 0,
      ));
    }
    if (!mounted) return;
    await GrnLabels.show(context,
      orgId: _orgId ?? '', branchId: (_detail['branch_id'] as String?) ?? _branchId,
      voucherNo: _detail['voucher_number'] as String? ?? '-',
      voucherDate: DateTime.tryParse('${_detail['voucher_date'] ?? ''}') ?? DateTime.now(),
      supplier: (_detail['suppliers'] as Map?)?['name'] as String? ?? '-',
      lines: lines);
  }

  Future<void> _print() async {
    final user = ref.read(currentUserProvider);
    final sup = _detail['suppliers'] as Map?;
    await VoucherPdf.printVoucher(
      watermark: VoucherPdf.docMark(_detail),
      voucherNumber: _detail['voucher_number'] as String? ?? '-',
      voucherTypeLabel: 'Goods Receipt Note',
      orgName: user?.orgName ?? 'Opstation',
      branchName: _detail['branches']?['name'] as String?,
      date: _detail['voucher_date'] != null ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : null,
      customerOrSupplier: sup?['name'] as String?,
      customerAddress: sup?['address'] as String?,
      customerContact: sup?['contact_person'] as String?,
      customerPhone: (sup?['contact_number'] ?? sup?['phone']) as String?,
      lines: _isDraft ? [] : _visibleItems.map((it) => VoucherLine(
        product: it['products']?['name'] as String? ?? '-',
        sku: it['products']?['sku'] as String?, uom: it['uoms']?['abbreviation'] as String?,
        qty: (it['qty_received'] as num?)?.toDouble() ?? 0,
      )).toList(),
      preparedBy: _meta.preparedBy, footerNote: _meta.purchaseFooterNote ?? _meta.footerNote,
      relatedRefs: {
        if (_detail['purchase_orders']?['voucher_number'] != null) 'PO #': _detail['purchase_orders']['voucher_number'] as String,
        if (_t(_detail['challan_no']) != null) 'Challan #': _t(_detail['challan_no'])!,
        // Vehicle Details — only the ones filled in.
        if (_t(_detail['vehicle_driver_name']) != null) 'Driver': _t(_detail['vehicle_driver_name'])!,
        if (_t(_detail['vehicle_driver_contact']) != null) 'Driver contact': _t(_detail['vehicle_driver_contact'])!,
        if (_t(_detail['vehicle_number']) != null) 'Vehicle #': _t(_detail['vehicle_number'])!,
      },
      // Middle sign-off becomes "Supervised By" when the GRN supervise flow is on.
      checkedByLabel: _superviseEnabled ? 'Supervised By' : null,
      checkedByName: _detail['supervised_by_name'] as String?,
      checkedByAt: _detail['supervised_at'] != null ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(_detail['supervised_at'] as String).toLocal()) : null,
      checkedBySignatureUrl: _detail['supervised_signature_url'] as String?,
      checkedByStampUrl: _detail['supervised_stamp_url'] as String?,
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
          ? const Center(child: Text('Select or create a GRN', style: TextStyle(fontSize: 16, color: AppTheme.textSecondary)))
          : _buildDetail(),
    ));
  }

  Widget _buildList() {
    final q = _search.toLowerCase().trim();
    final filtered = _grns.where((r) {
      final matchSearch = matchesQuery('${r['voucher_number'] ?? ''} ${r['suppliers']?['name'] ?? ''} ${r['purchase_orders']?['voucher_number'] ?? ''}', q);
      final st = r['status'] as String? ?? 'draft';
      final stNorm = st == 'saved' ? 'received' : st; // fold legacy 'saved'
      final matchStatus = _statusFilter == 'all' || stNorm == _statusFilter;
      final supervised = r['supervised_at'] != null;
      final matchSup = !_superviseEnabled || _supFilter == 'all'
          || (_supFilter == 'yes' && supervised)
          || (_supFilter == 'no' && !supervised && r['is_voided'] != true && st != 'draft');
      return matchSearch && matchStatus && matchSup;
    }).toList();
    return Container(decoration: const BoxDecoration(border: Border(right: BorderSide(color: AppTheme.border))), child: Column(children: [
      Padding(padding: const EdgeInsets.fromLTRB(20, 24, 20, 12), child: Row(children: [
        const Expanded(child: Text('Goods Receipt Notes', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700))),
        IconButton(icon: const Icon(Icons.add_circle, color: AppTheme.primary, size: 32), onPressed: _createNew, tooltip: 'New GRN'),
      ])),
      Padding(padding: const EdgeInsets.symmetric(horizontal: 20), child: TextField(
        decoration: const InputDecoration(hintText: 'Search GRN / supplier / PO#…', prefixIcon: Icon(Icons.search, size: 18), isDense: true),
        onChanged: (v) => setState(() => _search = v))),
      const SizedBox(height: 8),
      Padding(padding: const EdgeInsets.symmetric(horizontal: 20), child: Wrap(spacing: 6, runSpacing: 6, children: [
        _GrnFilterTab(label: 'All', value: 'all', current: _statusFilter, count: _grns.length, onTap: (v) => setState(() => _statusFilter = v)),
        _GrnFilterTab(label: 'Draft', value: 'draft', current: _statusFilter, count: _grns.where((r) { final s0 = r['status'] as String? ?? 'draft'; return (s0 == 'saved' ? 'received' : s0) == 'draft'; }).length, onTap: (v) => setState(() => _statusFilter = v)),
        _GrnFilterTab(label: 'Received', value: 'received', current: _statusFilter, count: _grns.where((r) { final s0 = r['status'] as String? ?? 'draft'; return (s0 == 'saved' ? 'received' : s0) == 'received'; }).length, onTap: (v) => setState(() => _statusFilter = v)),
        _GrnFilterTab(label: 'Partial', value: 'partially_received', current: _statusFilter, count: _grns.where((r) { final s0 = r['status'] as String? ?? 'draft'; return (s0 == 'saved' ? 'received' : s0) == 'partially_received'; }).length, onTap: (v) => setState(() => _statusFilter = v)),
        _GrnFilterTab(label: 'Invoiced', value: 'invoiced', current: _statusFilter, count: _grns.where((r) { final s0 = r['status'] as String? ?? 'draft'; return (s0 == 'saved' ? 'received' : s0) == 'invoiced'; }).length, onTap: (v) => setState(() => _statusFilter = v)),
      ])),
      if (_superviseEnabled && _isAdmin) ...[
        const SizedBox(height: 8),
        Padding(padding: const EdgeInsets.symmetric(horizontal: 20), child: Row(children: [
          const Text('Supervision', style: TextStyle(fontSize: 10.5, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
          const SizedBox(width: 8),
          Expanded(child: Wrap(spacing: 6, runSpacing: 6, children: [
            _GrnFilterTab(label: 'All', value: 'all', current: _supFilter, onTap: (v) => setState(() => _supFilter = v)),
            _GrnFilterTab(label: 'Supervised', value: 'yes', current: _supFilter, onTap: (v) => setState(() => _supFilter = v)),
            _GrnFilterTab(label: 'Pending', value: 'no', current: _supFilter, count: _grns.where((r) => r['supervised_at'] == null && r['is_voided'] != true && (r['status'] as String? ?? 'draft') != 'draft').length, onTap: (v) => setState(() => _supFilter = v)),
          ])),
        ])),
      ],
      const SizedBox(height: 12),
      Expanded(child: _listLoading ? const Center(child: BrandSpinner())
          : filtered.isEmpty ? const Center(child: BranchEmptyHint('No GRNs yet.', style: TextStyle(color: AppTheme.textSecondary)))
          : VoucherSortedList(items: filtered, builder: (vsRows) => ListView.separated(itemCount: vsRows.length, separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (_, i) {
                final r = vsRows[i]; final sel = r['id'] == _selectedId;
                final status = r['status'] as String? ?? 'draft';
                final locked = r['is_locked'] as bool? ?? false;
                return ListTile(dense: true, selected: sel, selectedTileColor: AppTheme.primary.withOpacity(0.06),
                  title: Row(children: [
                    Expanded(child: Text(r['voucher_number'] as String? ?? '-', style: TextStyle(fontWeight: FontWeight.w700, color: sel ? AppTheme.primary : null))),
                    if (_superviseEnabled && r['supervised_at'] != null) ...[
                      const _GrnSupListBadge(),
                      const SizedBox(width: 4),
                    ],
                    if (r['is_voided'] == true) const VoidedPill() else _GrnBadge(status: status, locked: locked, detail: _statusDetail(status == 'saved' ? 'received' : status, r['purchase_grn_items'] as List?)),
                  ]),
                  subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                    Text(r['suppliers']?['name'] as String? ?? '-', style: const TextStyle(fontSize: 11)),
                    if (r['purchase_orders']?['voucher_number'] != null) Text('← ${r['purchase_orders']['voucher_number']}', style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
                  ]),
                  onTap: () => _loadDetail(r['id'] as String));
              }))),
    ]));
  }

  Widget _buildDetail() {
    if (_detailLoading) return const Center(child: BrandSpinner());
    final sup = _detail['suppliers'] as Map?;
    final poVoucher = _detail['purchase_orders']?['voucher_number'] as String?;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Container(padding: EdgeInsets.fromLTRB(context.isMobile ? 14 : 24, 16, context.isMobile ? 12 : 24, 16), decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border))),
        child: AdaptiveHeaderRow(children: [
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(_detail['voucher_number'] as String? ?? '-', style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
            const Text('Goods Receipt Note', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, letterSpacing: 1.2)),
          ])),
          if (_isVoided)
            IconButton(icon: const Icon(Icons.print_outlined, color: AppTheme.textSecondary), onPressed: _print)
          else ...[
            if (_isDraft && !_isLocked) ...[
              ElevatedButton.icon(icon: const Icon(Icons.check_circle_outline, size: 16),
                  label: Text(_confirmBusy ? 'Confirming…' : 'Confirm Receipt'),
                  style: ElevatedButton.styleFrom(backgroundColor: AppTheme.success),
                  onPressed: _confirmBusy ? null : _confirmReceipt),
              const SizedBox(width: 8),
            ],
            if (_adjustMode) ...[
              ElevatedButton.icon(icon: const Icon(Icons.save_outlined, size: 16),
                  label: Text(_adjustBusy ? 'Saving…' : 'Save changes'),
                  style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary),
                  onPressed: _adjustBusy ? null : _saveAdjustments),
              const SizedBox(width: 6),
              TextButton(onPressed: _adjustBusy ? null : _cancelAdjust, child: const Text('Cancel')),
              const SizedBox(width: 8),
            ] else if (_canAdjust) ...[
              OutlinedButton.icon(icon: const Icon(Icons.edit_outlined, size: 16),
                  label: const Text('Edit quantities'),
                  onPressed: _enterAdjust),
              const SizedBox(width: 8),
            ],
            if (_superviseEnabled && _isAdmin) ...[
              if (_detail['supervised_at'] == null && _detail['is_voided'] != true)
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
              const SizedBox(width: 8),
            ],
            if (_canEditDate)
              IconButton(icon: const Icon(Icons.edit_calendar_outlined, color: AppTheme.textSecondary), tooltip: 'Edit date', onPressed: _pickDate),
            if (!_isDraft || !_isLocked || _canUnlock)
              IconButton(icon: Icon(_isLocked ? Icons.lock_open : Icons.lock_outline, color: _isLocked ? Colors.orange : AppTheme.textSecondary),
                  tooltip: _isLocked ? 'Unlock (admin)' : 'Lock', onPressed: _toggleLock),
            if (_labelsEnabled && _isConfirmed)
              Padding(padding: const EdgeInsets.only(right: 6), child: ElevatedButton.icon(
                  icon: const Icon(Icons.sell_outlined, size: 16),
                  label: const Text('Print labels'),
                  onPressed: _printLabels)),
            IconButton(icon: const Icon(Icons.print_outlined, color: AppTheme.textSecondary), onPressed: _print),
            if (_canDelete || _isDraft) deleteOrVoidButton(draft: !_isConfirmed, onDelete: _delete, onVoid: _void),
          ],
        ])),
      Expanded(child: SingleChildScrollView(padding: EdgeInsets.all(context.isMobile ? 12 : 24), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (_isVoided) VoidedBanner(_detail),
        Wrap(spacing: 12, runSpacing: 8, children: [
          _GrnChip(label: 'Supplier', value: sup?['name'] as String? ?? '-'),
          _GrnChip(label: 'Date', value: _detail['voucher_date'] != null ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : '-'),
          _GrnChip(label: 'Branch', value: _detail['branches']?['name'] as String? ?? '-'),
          if (poVoucher != null) _GrnChip(label: 'PO #', value: poVoucher),
          if (_isDirect) const _GrnChip(label: 'Receipt', value: 'Without PO'),
          if (_isDirect && _t(_detail['challan_no']) != null) _GrnChip(label: 'Challan #', value: _t(_detail['challan_no'])!),
          _GrnChip(label: 'Status', value: _statusDetail(_grnStatus, _items) ?? _prettyStatus(_detail['status'] as String?)),
          // Clickable invoice chip(s): jump straight to the PI raised on this GRN.
          for (final pi in _linkedPis)
            InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () => context.go('/erp/purchase-invoices?focus=${pi['id']}'),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.purple.withOpacity(0.08),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: Colors.purple.withOpacity(0.35))),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.receipt_long, size: 13, color: Colors.purple),
                  const SizedBox(width: 5),
                  Text('Invoice: ${pi['voucher_number'] ?? pi['id']}',
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Colors.purple)),
                  const SizedBox(width: 3),
                  const Icon(Icons.open_in_new, size: 11, color: Colors.purple),
                ]),
              ),
            ),
          if (_isLocked) const _GrnLockedChip(),
          if (_superviseEnabled && _detail['supervised_at'] != null)
            _GrnSupervisedChip(date: DateFormat('d MMM yyyy').format(DateTime.parse(_detail['supervised_at'] as String).toLocal())),
        ]),
        if (_isDraft && !_isLocked) Container(margin: const EdgeInsets.only(top: 12), padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(color: Colors.green.withOpacity(0.07), borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.green.withOpacity(0.25))),
          child: const Row(children: [Icon(Icons.edit_note, size: 15, color: Colors.green), SizedBox(width: 8),
            Expanded(child: Text('Adjust received quantities below, then click "Confirm Receipt" to move stock.', style: TextStyle(fontSize: 12, color: Colors.green)))])),
        if (_adjustMode) Container(margin: const EdgeInsets.only(top: 12), padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(color: AppTheme.primary.withOpacity(0.07), borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.primary.withOpacity(0.25))),
          child: const Row(children: [Icon(Icons.tune, size: 15, color: AppTheme.primary), SizedBox(width: 8),
            Expanded(child: Text('Editing a posted GRN. Changing a received quantity re-posts a correction — stock, cost layer and GL all move by the difference. Then click "Save changes".', style: TextStyle(fontSize: 12, color: AppTheme.primary)))])),
        if (_isConfirmed && !_isLocked && _linkedPis.isNotEmpty) Container(margin: const EdgeInsets.only(top: 12), padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(color: Colors.purple.withOpacity(0.06), borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.purple.withOpacity(0.25))),
          child: const Row(children: [Icon(Icons.info_outline, size: 15, color: Colors.purple), SizedBox(width: 8),
            Expanded(child: Text('This GRN is invoiced, so quantities are locked to keep GRNI and payables balanced. Adjust or delete the linked invoice first to edit the received quantities.', style: TextStyle(fontSize: 12, color: Colors.purple)))])),
        const SizedBox(height: 16),
        // Remarks (carried from the PO when it opted in; editable)
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Row(children: [
              Icon(Icons.sticky_note_2_outlined, size: 16, color: AppTheme.textSecondary),
              SizedBox(width: 6),
              Text('Remarks', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
            ]),
            const SizedBox(height: 6),
            RemarksField(
              key: ValueKey('grn-remarks-${_detail['id']}'),
              orgId: _orgId ?? '',
              initial: (_detail['remarks'] as String?) ?? '',
              enabled: !_isVoided,
              hint: 'Remarks (saved as you type; shown in the Inventory Ledger)',
              onChanged: (v) => _remarksCtrl.text = v,
              onSave: _autoSaveRemarks,
            ),
          ]),
        ),
        const SizedBox(height: 10),
        _vehicleSection(),
        if (_isDirect) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
            child: Row(children: [
              const Icon(Icons.description_outlined, size: 16, color: AppTheme.textSecondary),
              const SizedBox(width: 6),
              const Text('Supplier challan no.', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
              const SizedBox(width: 12),
              Expanded(child: TextField(controller: _challanCtrl, enabled: !_isVoided,
                  decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), hintText: 'Optional'),
                  onSubmitted: (_) => _saveChallan())),
              TextButton.icon(onPressed: _isVoided ? null : _saveChallan, icon: const Icon(Icons.save_outlined, size: 15), label: const Text('Save', style: TextStyle(fontSize: 12))),
            ]),
          ),
        ],
        const SizedBox(height: 16),
        if (_isDirect && _isDraft)
          Padding(padding: const EdgeInsets.only(bottom: 10), child: Align(alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(onPressed: _addDirectLine, icon: const Icon(Icons.add, size: 16), label: const Text('Add product')))),
        // Items table
        Container(decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
          child: Column(children: [
            Container(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10), decoration: const BoxDecoration(color: AppTheme.background, borderRadius: BorderRadius.vertical(top: Radius.circular(8))),
              child: const Row(children: [
                Expanded(flex: 4, child: Text('Product', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary))),
                Expanded(flex: 1, child: Text('UOM', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary))),
                Expanded(flex: 2, child: Text('Ordered', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary), textAlign: TextAlign.right)),
                Expanded(flex: 2, child: Text('Received', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary), textAlign: TextAlign.right)),
              ])),
            const Divider(height: 1),
            if (_items.isEmpty) const Padding(padding: EdgeInsets.symmetric(vertical: 20), child: Text('No items', style: TextStyle(color: AppTheme.textSecondary))),
            ..._items.map((it) {
              final id = it['id'] as String;
              final ordered = (it['qty_ordered'] as num?)?.toDouble() ?? 0;
              final received = (it['qty_received'] as num?)?.toDouble() ?? 0;
              final editing = _isDraft || _adjustMode;
              final shown = editing ? (double.tryParse(_receivedCtrl[id]?.text ?? '') ?? received) : received;
              String q(double v) => v.toStringAsFixed(v % 1 == 0 ? 0 : 2);
              // Why this line counts toward Partial (or excess).
              final String? note = ordered <= 0 ? null
                  : shown <= 0 ? (editing ? null : 'Not received · stays open on the PO')
                  : shown < ordered ? 'Short by ${q(ordered - shown)}'
                  : shown > ordered ? '+${q(shown - ordered)} excess' : null;
              final noteColor = shown > ordered ? Colors.blue.shade700 : (shown <= 0 ? AppTheme.textSecondary : AppTheme.warning);
              return Opacity(opacity: (!editing && shown <= 0) ? 0.55 : 1, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Row(children: [
                  Expanded(flex: 4, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(it['products']?['name'] as String? ?? '-', style: const TextStyle(fontSize: 13)),
                    if (it['products']?['sku'] != null) Text(it['products']!['sku'] as String, style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
                    if (_btProducts.containsKey(it['product_id'])) _batchLine(it),
                    if (note != null) Padding(padding: const EdgeInsets.only(top: 2), child: Text(note, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: noteColor))),
                  ])),
                  Expanded(flex: 1, child: Text(it['uoms']?['abbreviation'] as String? ?? '-', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
                  Expanded(flex: 2, child: Text(_isDirect ? '—' : ordered.toStringAsFixed(ordered % 1 == 0 ? 0 : 2), textAlign: TextAlign.right, style: const TextStyle(color: AppTheme.textSecondary))),
                  Expanded(flex: 2, child: (_isDraft || _adjustMode)
                      ? TextField(controller: _receivedCtrl[id],
                          decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 4, vertical: 4)),
                          textAlign: TextAlign.right, keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          // Autosave (debounced) so a typed value — especially 0 —
                          // persists even without pressing Enter.
                          onChanged: _isDraft ? (_) {
                            _qtySaveDebounce[id]?.cancel();
                            _qtySaveDebounce[id] = Timer(const Duration(milliseconds: 800), () {
                              if (mounted && _isDraft) _saveReceivedQty(id);
                            });
                          } : null,
                          onSubmitted: _isDraft ? (_) => _saveReceivedQty(id) : null)
                      : Text(received.toStringAsFixed(received % 1 == 0 ? 0 : 2), textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w700, color: AppTheme.primary))),
                  if (_isDirect && _isDraft)
                    SizedBox(width: 36, child: IconButton(padding: EdgeInsets.zero, iconSize: 18, tooltip: 'Remove', icon: const Icon(Icons.close, color: AppTheme.textSecondary), onPressed: () => _deleteDirectLine(it))),
                ])));
            }),
          ])),
        if (_superviseEnabled) ...[
          const SizedBox(height: 16),
          VoucherDocsPanel(
            voucherType: 'GRN',
            voucherId: _selectedId ?? '',
            voucherNumber: _detail['voucher_number'] as String? ?? '-',
            bucket: 'grn-documents',
            orgId: _orgId ?? '',
            userId: ref.read(currentUserProvider)?.id,
            canWrite: true,
          ),
          const SizedBox(height: 12),
          VoucherRemarksPanel(
            voucherType: 'GRN',
            voucherId: _selectedId ?? '',
            orgId: _orgId ?? '',
            userId: ref.read(currentUserProvider)?.id,
            userName: ref.read(currentUserProvider)?.name,
            canWrite: true,
            // New remarks by someone else show as unread with a "Read" button;
            // they drive the GRN pendency badge until acknowledged here.
            trackReads: true,
            onRead: () => ref.invalidate(grnRemarkPendingProvider),
          ),
        ],
        const SizedBox(height: 16),
        _GrnAuditTrail(voucherId: _selectedId ?? ''),
      ]))),
    ]);
  }
}

class _PoPickerDialog extends StatefulWidget {
  final List<Map<String, dynamic>> pos;
  const _PoPickerDialog({required this.pos});
  @override State<_PoPickerDialog> createState() => _PoPickerDialogState();
}
class _PoPickerDialogState extends State<_PoPickerDialog> {
  String _q = '';
  @override
  Widget build(BuildContext context) {
    final q = _q.toLowerCase();
    final filtered = widget.pos.where((p) => matchesQuery('${p['voucher_number'] ?? ''} ${p['suppliers']?['name'] ?? ''}', q)).toList();
    return AlertDialog(
      title: Text('Select Confirmed PO  ·  ${widget.pos.length} available'),
      content: SizedBox(width: 520, height: 440, child: Column(children: [
        TextField(decoration: const InputDecoration(hintText: 'Search PO # / supplier', prefixIcon: Icon(Icons.search, size: 18), isDense: true), onChanged: (v) => setState(() => _q = v), autofocus: true),
        const SizedBox(height: 12),
        Expanded(child: filtered.isEmpty ? const Center(child: Text('No confirmed POs.', style: TextStyle(color: AppTheme.textSecondary)))
          : ListView.separated(itemCount: filtered.length, separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (_, i) { final p = filtered[i]; return ListTile(dense: true,
                title: Text(p['voucher_number'] as String? ?? '-', style: const TextStyle(fontWeight: FontWeight.w700)),
                subtitle: Text('${p['suppliers']?['name'] ?? '-'}  ·  ${p['status'] ?? ''}', style: const TextStyle(fontSize: 11)),
                onTap: () => Navigator.pop(context, p)); })),
      ])),
      actions: [TextButton(onPressed: () => Navigator.pop(context, null), child: const Text('Cancel'))],
    );
  }
}

class _GrnChip extends StatelessWidget { final String label, value; const _GrnChip({required this.label, required this.value}); @override Widget build(BuildContext context) => Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(6), border: Border.all(color: AppTheme.border)), child: Row(mainAxisSize: MainAxisSize.min, children: [Text('$label: ', style: const TextStyle(color: AppTheme.textSecondary, fontSize: 11)), Text(value, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12))])); }
class _GrnLockedChip extends StatelessWidget { const _GrnLockedChip(); @override Widget build(BuildContext context) => Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6), decoration: BoxDecoration(color: Colors.orange.withOpacity(0.1), borderRadius: BorderRadius.circular(6), border: Border.all(color: Colors.orange.withOpacity(0.4))), child: const Row(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.lock_outline, size: 12, color: Colors.orange), SizedBox(width: 4), Text('Locked', style: TextStyle(fontSize: 11, color: Colors.orange, fontWeight: FontWeight.w600))])); }
class _GrnSupListBadge extends StatelessWidget { const _GrnSupListBadge(); @override Widget build(BuildContext context) => Container(padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2), decoration: BoxDecoration(color: AppTheme.success.withOpacity(0.12), borderRadius: BorderRadius.circular(4)), child: const Row(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.verified, size: 10, color: AppTheme.success), SizedBox(width: 2), Text('Supervised', style: TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: AppTheme.success))])); }
class _GrnSupervisedChip extends StatelessWidget { final String date; const _GrnSupervisedChip({required this.date}); @override Widget build(BuildContext context) => Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6), decoration: BoxDecoration(color: AppTheme.success.withOpacity(0.1), borderRadius: BorderRadius.circular(6), border: Border.all(color: AppTheme.success.withOpacity(0.4))), child: Row(mainAxisSize: MainAxisSize.min, children: [const Icon(Icons.verified, size: 12, color: AppTheme.success), const SizedBox(width: 4), Text('Supervised · $date', style: const TextStyle(fontSize: 11, color: AppTheme.success, fontWeight: FontWeight.w600))])); }
class _GrnBadge extends StatelessWidget { final String status; final bool locked; final String? detail; const _GrnBadge({required this.status, required this.locked, this.detail}); @override Widget build(BuildContext context) { Color bg; Color fg; String label; switch (status) { case 'received': case 'saved': bg = AppTheme.success.withOpacity(0.12); fg = AppTheme.success; label = 'Received'; if (detail != null) { bg = Colors.blue.withOpacity(0.12); fg = Colors.blue.shade700; label = detail!; } break; case 'partially_received': bg = AppTheme.warning.withOpacity(0.14); fg = AppTheme.warning; label = detail ?? 'Partial'; break; case 'invoiced': bg = Colors.purple.withOpacity(0.12); fg = Colors.purple; label = 'Invoiced'; break; default: bg = Colors.orange.withOpacity(0.12); fg = Colors.orange; label = 'Draft'; } return Container(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2), decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(4)), child: Text(label, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: fg))); } }
class _GrnFilterTab extends StatelessWidget { final String label, value, current; final int count; final ValueChanged<String> onTap; const _GrnFilterTab({required this.label, required this.value, required this.current, required this.onTap, this.count = 0}); @override Widget build(BuildContext context) { final active = value == current; return GestureDetector(onTap: () => onTap(value), child: Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4), decoration: BoxDecoration(color: active ? AppTheme.primary : AppTheme.background, borderRadius: BorderRadius.circular(12), border: Border.all(color: active ? AppTheme.primary : AppTheme.border)), child: Row(mainAxisSize: MainAxisSize.min, children: [Text(label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: active ? Colors.white : AppTheme.textSecondary)), if (count > 0) ...[const SizedBox(width: 5), Container(padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1), constraints: const BoxConstraints(minWidth: 15), decoration: BoxDecoration(color: active ? Colors.white.withOpacity(0.25) : AppTheme.warning, borderRadius: BorderRadius.circular(8)), child: Text('$count', textAlign: TextAlign.center, style: const TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: Colors.white, height: 1.3)))]]))); } }

class _GrnAuditTrail extends StatelessWidget {
  final String voucherId; const _GrnAuditTrail({required this.voucherId});
  @override Widget build(BuildContext context) {
    if (voucherId.isEmpty) return const SizedBox.shrink();
    return FutureBuilder<List<dynamic>>(
      future: Supabase.instance.client.from('voucher_audit_log').select('*, users(name)').eq('voucher_id', voucherId).eq('voucher_type', 'GRN').order('created_at', ascending: false).limit(20),
      builder: (ctx, snap) {
        if (!snap.hasData || (snap.data as List).isEmpty) return Container(margin: const EdgeInsets.only(top: 4), padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)), child: const Row(children: [Icon(Icons.history, size: 14, color: AppTheme.textSecondary), SizedBox(width: 8), Text('No activity logged yet', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))]));
        final entries = List<Map<String, dynamic>>.from(snap.data!);
        return Container(margin: const EdgeInsets.only(top: 4), padding: const EdgeInsets.all(12), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Audit Trail', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary, letterSpacing: 0.6)), const SizedBox(height: 8),
            ...entries.map((e) { final action = e['action'] as String? ?? '-'; final who = (e['users']?['name'] as String?) ?? ''; final ts = e['created_at'] != null ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(e['created_at'] as String).toLocal()) : ''; final details = e['details'] as String? ?? ''; Color color; switch (action) { case 'created': color = AppTheme.primary; break; case 'confirmed': color = AppTheme.success; break; case 'deleted': color = AppTheme.danger; break; case 'locked': color = Colors.orange; break; case 'unlocked': color = Colors.orange; break; case 'edited': color = AppTheme.warning; break; case 'supervised': color = AppTheme.success; break; case 'unsupervised': color = AppTheme.textSecondary; break; default: color = AppTheme.textSecondary; } return Padding(padding: const EdgeInsets.symmetric(vertical: 3), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [Icon(Icons.history, size: 13, color: color), const SizedBox(width: 8), Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Row(children: [Text(auditActionLabel(action), style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: color)), if (who.isNotEmpty) Text('  by $who', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)), const Spacer(), Text(ts, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary))]), if (details.isNotEmpty) Text(details, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary))]))])); }),
          ]));
      });
  }
}


class _GrnSupplierPickDialog extends StatefulWidget {
  final List<Map<String, dynamic>> suppliers;
  const _GrnSupplierPickDialog({required this.suppliers});
  @override
  State<_GrnSupplierPickDialog> createState() => _GrnSupplierPickDialogState();
}

class _GrnSupplierPickDialogState extends State<_GrnSupplierPickDialog> {
  String _q = '';
  @override
  Widget build(BuildContext context) {
    final filtered = widget.suppliers.where((s) => matchesQuery('${s['name'] ?? ''}', _q.toLowerCase())).toList();
    return AlertDialog(
      title: const Text('Select supplier'),
      content: SizedBox(width: 460, height: 420, child: Column(children: [
        TextField(decoration: const InputDecoration(hintText: 'Search supplier…', prefixIcon: Icon(Icons.search, size: 18), isDense: true),
            onChanged: (v) => setState(() => _q = v), autofocus: true),
        const SizedBox(height: 10),
        Expanded(child: ListView.separated(
          itemCount: filtered.length, separatorBuilder: (_, __) => const Divider(height: 1),
          itemBuilder: (_, i) => ListTile(dense: true,
              title: Text('${filtered[i]['name'] ?? '-'}', style: const TextStyle(fontWeight: FontWeight.w600)),
              onTap: () => Navigator.pop(context, filtered[i])))),
      ])),
      actions: [TextButton(onPressed: () => Navigator.pop(context, null), child: const Text('Cancel'))],
    );
  }
}
