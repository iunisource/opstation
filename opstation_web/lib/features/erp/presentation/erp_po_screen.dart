import 'dart:async';
import 'package:opstation_web/core/utils/unique_id.dart';
import 'package:flutter/material.dart';
import '../../../core/widgets/saving_overlay.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/utils/voucher_audit_policy.dart';
import 'package:intl/intl.dart';
import '../../../core/format/money.dart';
import '../../../core/search/text_search.dart';
import '../../../core/utils/friendly_error.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/audit_label.dart';
import '../../../core/layout/main_layout.dart';
import '../../../core/layout/collapsible_list_pane.dart';
import '../../auth/auth_controller.dart';
import '../widgets/void_flow.dart';
import '../services/voucher_pdf.dart';
import '../services/voucher_meta.dart';
import '../../../core/permissions/access_control.dart';
import '../../../core/widgets/product_picker.dart';
import 'package:opstation_web/core/widgets/branch_empty_hint.dart';
import 'package:opstation_web/core/widgets/voucher_sort.dart';
import '../../../core/format/time_format.dart';
import '../services/voucher_prefix.dart';
import '../widgets/remarks_field.dart';

class ErpPurchaseScreen extends ConsumerStatefulWidget {
  const ErpPurchaseScreen({super.key, this.focusId, this.seedProductId, this.seedQty, this.seedBranchId});
  final String? focusId;
  final String? seedProductId; // from Low Stock "Make PO" — seed a new PO line
  final String? seedQty;
  final String? seedBranchId;
  @override
  ConsumerState<ErpPurchaseScreen> createState() => _ErpPurchaseScreenState();
}

class _ErpPurchaseScreenState extends ConsumerState<ErpPurchaseScreen> {
  List<Map<String, dynamic>> _pos = [];
  List<Map<String, dynamic>> _products = [];
  Map<String, double> _prodCost = {}; // product_id -> cost_price (for the Rates column)
  bool _hideGroupsEnabled = false;
  Map<String, Set<String>> _hiddenByBranch = {};
  List<Map<String, dynamic>> _uoms = [];
  List<Map<String, dynamic>> _suppliers = [];
  String? _selectedId;
  Map<String, dynamic> _detail = {};
  List<Map<String, dynamic>> _items = [];
  VoucherMeta _meta = VoucherMeta();
  bool _approvalRequired = false;       // per-open PO (detail)
  bool _orgApprovalRequired = false;   // org toggle (drives list pending chips)
  bool _showStockConsumption = false;
  bool _showFgStock = false; // org.po_fg_stock — finished-goods stock per raw line
  Map<String, Map<String, dynamic>> _lineMetrics = {};
  Map<String, String> _branchNames = {};

  String _q(double v) => v.toStringAsFixed(v % 1 == 0 ? 0 : 1);

  /// Small list of stock per branch for one product (tap on "All branches").
  void _showBranchStock(String productName, Map<String, double> byBranch) {
    final thisBranch = '${_detail['branch_id'] ?? ''}';
    final entries = byBranch.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    final total = byBranch.values.fold<double>(0, (a, b) => a + b);
    showDialog(context: context, builder: (ctx) => AlertDialog(
      title: Text(productName, style: const TextStyle(fontSize: 15)),
      content: SizedBox(width: 340, child: Column(mainAxisSize: MainAxisSize.min, children: [
        for (final e in entries)
          Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Row(children: [
            Expanded(child: Text(_branchNames[e.key] ?? e.key,
                style: TextStyle(fontSize: 13, fontWeight: e.key == thisBranch ? FontWeight.w700 : FontWeight.w400))),
            if (e.key == thisBranch)
              const Padding(padding: EdgeInsets.only(right: 8),
                  child: Text('this PO', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary))),
            Text(_q(e.value), style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600,
                color: e.value < 0 ? AppTheme.danger : AppTheme.textPrimary)),
          ])),
        const Divider(),
        Row(children: [
          const Expanded(child: Text('All branches', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700))),
          Text(_q(total), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w800)),
        ]),
      ])),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
    ));
  }
  bool _hasGrn = false; // true if any GRN exists against this PO (cascade lock)
  Set<String> _closeReqIds = {}; // POs with a close request waiting for an admin (SQL 365)
  bool _listLoading = true;
  bool _detailLoading = false;
  int _auditRefresh = 0; // bump to force the audit trail to reload
  bool _datesEditable = false;
  String _search = '';
  String _filter = 'all';
  String? _addProductId;
  String? _addUomId;
  final _addQtyCtrl = TextEditingController(text: '1');
  final _remarksCtrl = TextEditingController();
  bool _copyRemarks = false;
  final _addQtyFocus = FocusNode();
  final Map<String, TextEditingController> _lineQtyCtrls = {};
  // Live line edits: the total follows every keystroke, the save is debounced and also runs on Done / tap-out.
  // _persistedQty / _persistedRate hold what is actually saved, so a no-op is skipped and the audit "from" is right.
  final Map<String, double> _persistedQty = {};
  final Map<String, double> _persistedRate = {};
  final Map<String, Timer> _lineTimers = {};
  final Set<String> _lineSaving = {};
  final Set<String> _lineRerun = {};
  final Map<String, TextEditingController> _lineRateCtrls = {};
  final Map<String, TextEditingController> _lineDescCtrls = {}; // free-text item descriptions

  // The seed batch (from Low Stock "Make PO") already applied, so revisiting
  // the same URL doesn't create a duplicate PO but a NEW seed batch does.
  String? _seedHandled;

  @override
  void initState() {
    super.initState();
    _loadList();
    _loadLookups();
    if (widget.focusId != null) _loadDetail(widget.focusId!);
    if (widget.seedProductId != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _seedNewPo());
    }
  }

  // go_router REUSES a mounted screen when navigating to the same route with
  // new query params — initState never re-runs. Low Stock's "Make PO" lands
  // here whenever the Purchase screen was already visited this session, so the
  // seed must also be handled on widget update or it is silently ignored.
  @override
  void didUpdateWidget(covariant ErpPurchaseScreen old) {
    super.didUpdateWidget(old);
    final seed = widget.seedProductId;
    if (seed != null && seed != old.seedProductId && seed != _seedHandled) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _seedNewPo());
    }
    if (widget.focusId != null && widget.focusId != old.focusId) {
      _loadDetail(widget.focusId!);
    }
  }

  // Seed a brand-new PO from the Low Stock report's "Make PO": pick a supplier,
  // create the draft, then auto-add the shortfall product line(s).
  Future<void> _seedNewPo() async {
    final seed = widget.seedProductId;
    if (seed == null || seed == _seedHandled) return;
    _seedHandled = seed;
    if (_suppliers.isEmpty || _products.isEmpty) { await _loadLookups(); }
    // _createNew returns the new PO's id once its detail is fully loaded —
    // reading _detail immediately after used to race the unawaited load and
    // bail out with a created-but-empty (or seemingly uncreated) PO.
    final poId = await _createNew(); // supplier pick + create + load detail
    if (poId == null) { _seedHandled = null; return; } // supplier picker cancelled — allow retry
    // seedProductId / seedQty may be comma-separated for a bulk "Make PO".
    final ids = seed.split(',').where((e) => e.trim().isNotEmpty).toList();
    final qtys = (widget.seedQty ?? '').split(',');
    for (var i = 0; i < ids.length; i++) {
      final pid = ids[i].trim();
      final prod = _products.firstWhere((p) => p['id'] == pid, orElse: () => {});
      if (prod.isEmpty) continue;
      _addProductId = pid;
      _addUomId = prod['base_uom_id'] as String?;
      _addQtyCtrl.text = (i < qtys.length && qtys[i].trim().isNotEmpty) ? qtys[i].trim() : '1';
      await _addItem();
    }
    if (mounted) setState(() {});
  }
  @override
  void dispose() {
    for (final t in _lineTimers.values) { t.cancel(); }
    for (final c in _lineQtyCtrls.values) { c.dispose(); }
    for (final c in _lineRateCtrls.values) { c.dispose(); }
    for (final c in _lineDescCtrls.values) { c.dispose(); }
    _addQtyCtrl.dispose();
    _remarksCtrl.dispose();
    _addQtyFocus.dispose();
    super.dispose();
  }

  // ── Rates column (per-PO, remembered in purchase_orders.show_rates) ──────
  bool get _showRates => _detail['show_rates'] as bool? ?? false;
  double _costOf(String? productId) => _prodCost[productId] ?? 0;
  // The rate for a line: its saved unit_cost if set, else the product cost price.
  double _effRate(Map<String, dynamic> it) {
    final uc = (it['unit_cost'] as num?)?.toDouble() ?? 0;
    return uc > 0 ? uc : _costOf(it['product_id'] as String?);
  }
  double get _grandTotal => _items.fold(0.0, (s, it) =>
      s + ((it['quantity_ordered'] as num?)?.toDouble() ?? 0) * _effRate(it));
  double get _totalQty => _items.fold(0.0, (s, it) =>
      s + ((it['quantity_ordered'] as num?)?.toDouble() ?? 0));

  String? get _orgId => ref.read(currentUserProvider)?.orgId;
  List<Map<String, dynamic>> get _visibleProducts {
    if (!_hideGroupsEnabled) return _products;
    final bid = ref.read(selectedBranchProvider)?['id'] as String?;
    final hidden = bid == null ? null : _hiddenByBranch[bid];
    if (hidden == null || hidden.isEmpty) return _products;
    return _products.where((p) => !hidden.contains(p['product_main_group'])).toList();
  }
  String? get _branchId => ref.read(selectedBranchProvider)?['id'] as String?;
  bool get _isLocked => _detail['is_locked'] as bool? ?? false;
  bool get _isDraft  => !_isLocked;
  bool get _isVoided => _detail['voided_at'] != null;
  // Never submitted (never locked / approved / rejected) and nothing received:
  // the only state in which a PO may still be deleted. Anything else is voided.
  bool get _isUnsubmittedDraft => !_isLocked && _detail['approved_at'] == null &&
      _detail['rejected_at'] == null && !_hasGrn;
  bool get _isRejected => _detail['rejected_at'] != null && !_isLocked && !_isVoided;
  // Set on detail load from Admin Settings: may this user acknowledge the
  // rejection (a designated recipient, or the creator when none designated)?
  bool _canAckReject = false;
  bool get _rejectUnacked => _isRejected && _detail['reject_ack_at'] == null;
  // Line items can be added/deleted while no GRN exists (standalone) and the PO
  // isn't voided. Once a GRN is raised, lines are cascade-locked — even for
  // admins. Editing an approved PO clears its approval (re-approval required).
  bool get _canEditLines => !_hasGrn && !_isVoided;
  bool get _canDelete { final r = ref.read(currentUserProvider)?.role; return r == WebUserRole.masterAdmin || r == WebUserRole.admin; }
  bool get _canUnlock { final r = ref.read(currentUserProvider)?.role; return r == WebUserRole.masterAdmin || r == WebUserRole.admin; }
  bool get _isAdmin { final r = ref.read(currentUserProvider)?.role; return r == WebUserRole.masterAdmin || r == WebUserRole.admin; }
  // ── Close requests (SQL 365). Non-admins can't void, so they ask for it. ──
  bool get _closeReqSupported => _detail.containsKey('close_req_status');
  bool get _closeReqPending => _detail['close_req_status'] == 'pending' && !_isVoided;
  bool get _canRequestClose => _closeReqSupported && !_isAdmin && !_isVoided && !_hasGrn &&
      !_closeReqPending && _detail['status'] != 'received' && _detail['status'] != 'invoiced';
  bool get _canEditDate => (_datesEditable || _isAdmin) && !_isLocked && !_isVoided;
  bool get _canApprove {
    final access = ref.read(accessSyncProvider);
    if (access == null) {
      final r = ref.read(currentUserProvider)?.role;
      return r == WebUserRole.masterAdmin || r == WebUserRole.admin || r == WebUserRole.superAdmin;
    }
    return access.canViewReportAt('po_approve', _detail['branch_id'] as String?);
  }

  void _showSnack(String m) { if (!mounted) return; ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating)); }

  Future<void> _pickDate() async {
    final cur = _detail['voucher_date'] != null ? DateTime.tryParse(_detail['voucher_date'] as String) : null;
    final picked = await showDatePicker(context: context, initialDate: cur ?? DateTime.now(),
        firstDate: DateTime(2020), lastDate: DateTime(2100));
    if (picked == null) return;
    final iso = DateFormat('yyyy-MM-dd').format(picked);
    try {
      await Supabase.instance.client.from('purchase_orders')
          .update({'voucher_date': iso, 'updated_at': DateTime.now().toUtc().toIso8601String()})
          .eq('id', _detail['id']);
      if (mounted) setState(() => _detail['voucher_date'] = iso);
      await _logAudit(_detail['id'] as String, 'date_changed',
          'Date: ${cur == null ? '—' : DateFormat('d MMM yyyy').format(cur)} → ${DateFormat('d MMM yyyy').format(picked)}');
      _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }


  Future<void> _loadLookups() async {
    final orgId = _orgId; if (orgId == null) return;
    final client = Supabase.instance.client;
    final results = await Future.wait([
      client.from('products').select('id,name,sku,base_uom_id,product_main_group,cost_price,is_free_text').eq('org_id', orgId).eq('is_active', true).order('name').limit(10000),
      client.from('uoms').select().eq('org_id', orgId).order('name'),
    ]);
    // Paginated suppliers
    final List<Map<String, dynamic>> sup = [];
    var off = 0;
    while (true) {
      final p = await client.from('suppliers').select('id,name').eq('org_id', orgId).order('name').range(off, off + 999);
      sup.addAll(List<Map<String, dynamic>>.from(p));
      if (p.length < 1000) break;
      off += 1000;
    }
    bool hideOn = false; final Map<String, Set<String>> hiddenBy = {};
    try {
      final hc = await client.from('app_config').select('value').eq('org_id', orgId).eq('key', 'org.hide_main_groups_by_branch').maybeSingle();
      hideOn = (hc?['value'] as String?) == 'true';
      if (hideOn) {
        final hr = await client.from('branch_hidden_main_groups').select('branch_id, main_group').eq('org_id', orgId);
        for (final r in hr as List) { (hiddenBy[r['branch_id'] as String] ??= <String>{}).add(r['main_group'] as String); }
      }
    } catch (_) {}
    final prods = List<Map<String, dynamic>>.from(results[0]);
    final costMap = {for (final p in prods) p['id'] as String: (p['cost_price'] as num? ?? 0).toDouble()};
    if (mounted) setState(() { _products = prods; _prodCost = costMap; _uoms = List<Map<String, dynamic>>.from(results[1]); _suppliers = sup; _hideGroupsEnabled = hideOn; _hiddenByBranch = hiddenBy; });
  }

  Future<void> _loadList() async {
    final orgId = _orgId; final branchId = _branchId;
    if (orgId == null) return;
    setState(() => _listLoading = true);
    try {
      var q = Supabase.instance.client.from('purchase_orders')
          .select('id,voucher_number,voucher_date,status,is_locked,voided_at,approved_at,rejected_at,reject_ack_at,created_by,supplier_id,suppliers(name),branches(name)')
          .eq('org_id', orgId);
      if (branchId != null) q = q.eq('branch_id', branchId);
      final r = await q.order('voucher_date', ascending: false).order('voucher_number', ascending: false).limit(2000);
      bool orgApproval = false;
      try {
        final cfg = await Supabase.instance.client.from('app_config').select('value')
            .eq('org_id', orgId).eq('key', 'org.po_approval_required').maybeSingle();
        orgApproval = (cfg?['value'] as String?) == 'true';
      } catch (_) {}
      Set<String> closeReq = {};
      try {
        var cq = Supabase.instance.client.from('purchase_orders').select('id')
            .eq('org_id', orgId).eq('close_req_status', 'pending').isFilter('voided_at', null);
        if (branchId != null) cq = cq.eq('branch_id', branchId);
        closeReq = {for (final x in (await cq) as List) x['id'] as String};
      } catch (_) {/* feature not set up yet — no close-request markers */}
      setState(() { _pos = List<Map<String, dynamic>>.from(r); _orgApprovalRequired = orgApproval;
        _closeReqIds = closeReq; if (closeReq.isEmpty && _filter == 'closereq') _filter = 'all'; _listLoading = false; });
    } catch (e) { _showSnack(friendlyError('Could not load', e)); setState(() => _listLoading = false); }
  }

  Future<void> _loadDetail(String id) async {
    setState(() { _detailLoading = true; _selectedId = id; });
    try {
      final client = Supabase.instance.client;
      final po = await client.from('purchase_orders').select('*,suppliers(*),branches(name)').eq('id', id).maybeSingle();
      // A deep link (e.g. the PO-arrival email) can point at a PO that isn't
      // visible in the current session — most often because it belongs to a
      // different organization than the one you're signed into. Handle that
      // gracefully instead of surfacing a raw database error.
      if (po == null) {
        // A deep link (PO-arrival email) can point at a PO in another org this
        // user is a member of. RLS hides it, so we can't see its org directly;
        // ask the DB (SECURITY DEFINER, member-checked) which org owns it. If
        // the user belongs to that org, offer to switch and open it in place.
        String? ownerOrg;
        String ownerName = 'another organization';
        try {
          final res = await client.rpc('rpc_po_org_for_member', params: {'p_po_id': id});
          final list = List<Map<String, dynamic>>.from(res as List? ?? const []);
          if (list.isNotEmpty) {
            ownerOrg = list.first['org_id'] as String?;
            ownerName = (list.first['org_name'] as String?) ?? ownerName;
          }
        } catch (_) {}
        if (ownerOrg != null && ownerOrg != _orgId && mounted) {
          final go = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('Switch organization?'),
              content: Text('This purchase order belongs to $ownerName. '
                  'Switch to that organization to open it?'),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
                ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Switch & open')),
              ],
            ),
          );
          if (go == true) {
            try {
              await ref.read(authControllerProvider.notifier).switchOrg(ownerOrg);
              if (mounted) {
                // Reload the screen's data under the newly active org, then the PO.
                _loadList();
                _loadLookups();
                _loadDetail(id);
              }
            } catch (e) {
              if (mounted) {
                _showSnack(friendlyError('Could not switch organization', e));
                setState(() { _detailLoading = false; _selectedId = null; });
              }
            }
            return;
          }
        }
        if (mounted) {
          _showSnack('That purchase order isn\'t available under this login — it '
              'belongs to a different organization. Sign in to the organization '
              'that owns it, then open the link again.');
          setState(() { _detailLoading = false; _selectedId = null; });
        }
        return;
      }
      final items = await client.from('purchase_order_items').select('*,products(name,sku),uoms(abbreviation)').eq('purchase_order_id', id);
      final meta = await VoucherMeta.fetch(orgId: _orgId ?? '', customerId: null, createdById: po['created_by'] as String?);
      final cfg = await client.from('app_config').select('key,value').eq('org_id', _orgId ?? '')
          .inFilter('key', ['org.po_approval_required', 'org.po_show_stock_consumption',
            'org.voucher_dates_editable', 'org.po_fg_stock', 'org.po_fg_branch_id']);
      bool approvalReq = false, showSC = false, datesEd = false, showFg = false;
      String fgBranch = 'all';
      for (final r in cfg as List) {
        if (r['key'] == 'org.po_approval_required') approvalReq = r['value'] == 'true';
        if (r['key'] == 'org.po_show_stock_consumption') showSC = r['value'] == 'true';
        if (r['key'] == 'org.voucher_dates_editable') datesEd = r['value'] == 'true';
        if (r['key'] == 'org.po_fg_stock') showFg = r['value'] == 'true';
        if (r['key'] == 'org.po_fg_branch_id') fgBranch = (r['value'] as String? ?? 'all');
      }
      final itemList = List<Map<String, dynamic>>.from(items);
      Map<String, Map<String, dynamic>> metrics = {};
      if (showSC) {
        final pids = itemList.map((it) => it['product_id'] as String).toSet().toList();
        if (pids.isNotEmpty) {
          try {
            final m = await client.rpc('rpc_po_line_metrics', params: {
              'p_org_id': _orgId ?? '', 'p_branch_id': po['branch_id'], 'p_product_ids': pids,
            });
            for (final r in m as List) {
              metrics[r['product_id'] as String] = {
                'on_hand': (r['on_hand'] as num?)?.toDouble() ?? 0,
                'avg': (r['avg_monthly_out'] as num?)?.toDouble() ?? 0,
              };
            }
          } catch (_) {}
          // Stock in every branch (subtle "All branches" hint on each line).
          try {
            final rows = await client.from('inventory_stock')
                .select('product_id, branch_id, quantity')
                .eq('org_id', _orgId ?? '').inFilter('product_id', pids).limit(20000);
            final br = await client.from('branches').select('id, name').eq('org_id', _orgId ?? '');
            _branchNames = {for (final b in br as List) '${b['id']}': (b['name'] as String?) ?? ''};
            for (final r in rows as List) {
              final q = (r['quantity'] as num?)?.toDouble() ?? 0;
              if (q == 0) continue;
              final m = metrics.putIfAbsent(r['product_id'] as String, () => {});
              final byBranch = (m['by_branch'] as Map<String, double>?) ?? <String, double>{};
              final bid = '${r['branch_id']}';
              byBranch[bid] = (byBranch[bid] ?? 0) + q;
              m['by_branch'] = byBranch;
            }
          } catch (_) {/* best-effort */}
        }
      }
      // ── Finished-goods stock per raw line (BOM reverse lookup) ────────────
      // raw product -> BOM(s) using it as a component -> the BOM's finished
      // product -> that FG's stock at the configured branch ('all' = summed).
      // All batched: 3 queries total regardless of line count.
      if (showFg) {
        try {
          final pids = itemList.map((it) => it['product_id'] as String).toSet().toList();
          if (pids.isNotEmpty) {
            final comps = await client.from('bom_components')
                .select('bom_id, product_id').inFilter('product_id', pids)
                .limit(10000);
            final bomIds = <String>{
              for (final c in (comps as List)) '${c['bom_id']}'
            }.toList();
            if (bomIds.isNotEmpty) {
              // Active BOMs only — a superseded assembly must not link a raw
              // to a finished good it no longer feeds.
              final heads = await client.from('bom_headers')
                  .select('id, product_id').eq('org_id', _orgId ?? '')
                  .eq('status', 'active')
                  .inFilter('id', bomIds);
              final bomFg = <String, String>{
                for (final h in (heads as List))
                  '${h['id']}': h['product_id'] as String
              };
              // raw -> set of FG products (a raw may feed multiple BOMs).
              final rawFgs = <String, Set<String>>{};
              for (final c in comps) {
                final fg = bomFg['${c['bom_id']}'];
                if (fg != null) {
                  (rawFgs[c['product_id'] as String] ??= {}).add(fg);
                }
              }
              final fgIds = rawFgs.values.expand((s) => s).toSet().toList();
              if (fgIds.isNotEmpty) {
                var sq = client.from('inventory_stock')
                    .select('product_id, quantity')
                    .eq('org_id', _orgId ?? '')
                    .inFilter('product_id', fgIds);
                if (fgBranch != 'all' && fgBranch.isNotEmpty) {
                  sq = sq.eq('branch_id', fgBranch);
                }
                final fgStock = <String, double>{};
                for (final s in (await sq) as List) {
                  final pid = s['product_id'] as String;
                  fgStock[pid] = (fgStock[pid] ?? 0) +
                      ((s['quantity'] as num?)?.toDouble() ?? 0);
                }
                rawFgs.forEach((raw, fgs) {
                  double total = 0;
                  for (final fg in fgs) {
                    total += fgStock[fg] ?? 0;
                  }
                  final m = metrics.putIfAbsent(raw, () => {});
                  m['fg_on_hand'] = total;
                  m['fg_count'] = fgs.length;
                });
              }
            }
          }
        } catch (_) {/* FG info is best-effort; the PO renders without it */}
      }
      bool hasGrn = false;
      try {
        // Voided GRNs don't count — once every GRN is voided the PO is editable again.
        final g = await client.from('purchase_grns').select('id, is_voided, voided_at').eq('po_id', id);
        hasGrn = (g as List).any((r) => !isVoidedRow(r as Map));
      } catch (_) {}
      // Who may acknowledge a rejection (Admin Settings: designated users, or
      // the creator when none are designated). Off when the toggle is off.
      bool canAck = false;
      try {
        final me = ref.read(currentUserProvider);
        final org = po['org_id'] as String?;
        if (me != null && org != null && po['rejected_at'] != null) {
          final scope = await poRejectAlertScope(org, me.id);
          canAck = scope == 'all' || (scope == 'mine' && po['created_by'] == me.id);
        }
      } catch (_) {}
      _canAckReject = canAck;
      _persistedQty.clear(); _persistedRate.clear();
      for (final t in _lineTimers.values) { t.cancel(); }
      _lineTimers.clear();
      setState(() { _detail = Map<String, dynamic>.from(po); _items = itemList; _meta = meta;
        _approvalRequired = approvalReq; _showStockConsumption = showSC; _showFgStock = showFg;
        _lineMetrics = metrics; _datesEditable = datesEd;
        _hasGrn = hasGrn;
        _remarksCtrl.text = (po['remarks'] as String?) ?? '';
        _copyRemarks = po['copy_remarks'] == true;
        _syncLineCtrls();
        _detailLoading = false; });
    } catch (e) { _showSnack(friendlyError('Could not open this', e)); setState(() => _detailLoading = false); }
  }

  void _syncLineCtrls() {
    final ids = _items.map((i) => i['id'] as String).toSet();
    for (final k in _lineQtyCtrls.keys.where((k) => !ids.contains(k)).toList()) {
      _lineQtyCtrls.remove(k)?.dispose();
    }
    for (final k in _lineRateCtrls.keys.where((k) => !ids.contains(k)).toList()) {
      _lineRateCtrls.remove(k)?.dispose();
    }
    for (final it in _items) {
      final id = it['id'] as String;
      final qty = (it['quantity_ordered'] as num?)?.toDouble() ?? 0;
      final txt = qty.toStringAsFixed(qty % 1 == 0 ? 0 : 2);
      final c = _lineQtyCtrls[id];
      if (c == null) {
        _lineQtyCtrls[id] = TextEditingController(text: txt);
      } else if (c.text != txt) {
        c.text = txt;
      }
      final rate = _effRate(it);
      final rtxt = rate == 0 ? '' : rate.toStringAsFixed(2);
      final rc = _lineRateCtrls[id];
      if (rc == null) {
        _lineRateCtrls[id] = TextEditingController(text: rtxt);
      } else if (rc.text != rtxt) {
        rc.text = rtxt;
      }
      final dtxt = (it['description'] as String?) ?? '';
      final dc = _lineDescCtrls[id];
      if (dc == null) {
        _lineDescCtrls[id] = TextEditingController(text: dtxt);
      } else if (dc.text != dtxt && !dc.selection.isValid) {
        dc.text = dtxt;
      }
    }
    for (final k in _lineDescCtrls.keys.where((k) => !ids.contains(k)).toList()) {
      _lineDescCtrls.remove(k)?.dispose();
    }
  }

  bool _isFreeText(Map<String, dynamic> it) {
    final p = _products.firstWhere((p) => p['id'] == it['product_id'], orElse: () => const {});
    return p['is_free_text'] == true;
  }

  // Save a free-text line's custom description.
  Future<void> _updateLineDesc(String itemId) async {
    if (!_canEditLines) return;
    final c = _lineDescCtrls[itemId];
    final txt = c?.text.trim() ?? '';
    final cur = (_items.firstWhere((i) => i['id'] == itemId, orElse: () => <String, dynamic>{})['description'] as String?) ?? '';
    if (cur == txt) return;
    try {
      await Supabase.instance.client.from('purchase_order_items')
          .update({'description': txt.isEmpty ? null : txt}).eq('id', itemId);
      final idx = _items.indexWhere((i) => i['id'] == itemId);
      if (idx >= 0) _items[idx]['description'] = txt.isEmpty ? null : txt;
      final dName = (idx >= 0 ? (_items[idx]['products']?['name'] as String?) : null) ?? 'Line';
      await _logAudit(_detail['id'] as String, 'line_edited',
          '$dName description: "${cur.isEmpty ? '—' : cur}" → "${txt.isEmpty ? '—' : txt}"');
      await _resetApprovalIfNeeded(why: 'the description of $dName changed');
    } catch (e) { _showSnack(friendlyError('Failed to save description', e)); }
  }

  // Called on every keystroke of a qty / rate box: update the line (and so the totals) at once, save shortly after.
  void _liveEditLine(String itemId, {double? qty, double? rate}) {
    if (!_canEditLines) return;
    final idx = _items.indexWhere((i) => i['id'] == itemId);
    if (idx < 0) return;
    if (qty != null && qty > 0) {
      _persistedQty.putIfAbsent(itemId, () => (_items[idx]['quantity_ordered'] as num?)?.toDouble() ?? 0);
      setState(() => _items[idx]['quantity_ordered'] = qty);
    }
    if (rate != null && rate >= 0) {
      _persistedRate.putIfAbsent(itemId, () => (_items[idx]['unit_cost'] as num?)?.toDouble() ?? 0);
      setState(() => _items[idx]['unit_cost'] = rate);
    }
    final key = qty != null ? 'q$itemId' : 'r$itemId';
    _lineTimers[key]?.cancel();
    _lineTimers[key] = Timer(const Duration(milliseconds: 700), () {
      if (!mounted) return;
      if (qty != null) { _updateLineQty(itemId); } else { _updateLineRate(itemId); }
    });
  }

  // Inline edit of a line's rate (unit_cost). Allowed while lines are editable.
  Future<void> _updateLineRate(String itemId) async {
    if (!_canEditLines) return;
    final c = _lineRateCtrls[itemId];
    final rate = double.tryParse(c?.text.trim() ?? '') ?? -1;
    if (rate < 0) { _showSnack('Rate must be 0 or more'); return; }
    _lineTimers.remove('r$itemId')?.cancel();
    final cur = _persistedRate[itemId] ?? (_items.firstWhere((i) => i['id'] == itemId, orElse: () => <String, dynamic>{})['unit_cost'] as num?)?.toDouble() ?? 0;
    if (cur == rate) { _persistedRate.remove(itemId); return; }
    if (_lineSaving.contains('r$itemId')) { _lineRerun.add('r$itemId'); return; }
    _lineSaving.add('r$itemId');
    try {
      await Supabase.instance.client.from('purchase_order_items')
          .update({'unit_cost': rate}).eq('id', itemId);
      _persistedRate[itemId] = rate;
      if (mounted) {
        setState(() {
        final idx = _items.indexWhere((i) => i['id'] == itemId);
        if (idx >= 0) _items[idx]['unit_cost'] = rate;
      });
      }
    } catch (e) {
      // Not saved: put the line (and the total) back to what is saved.
      final idx = _items.indexWhere((i) => i['id'] == itemId);
      if (idx >= 0 && _persistedRate.containsKey(itemId)) {
        if (mounted) setState(() => _items[idx]['unit_cost'] = _persistedRate[itemId]);
        _lineRateCtrls[itemId]?.text = (_persistedRate[itemId]! == 0) ? '' : _persistedRate[itemId]!.toStringAsFixed(2);
      }
      _showSnack(friendlyError('That did not save', e));
    } finally {
      _lineSaving.remove('r$itemId');
      if (_lineRerun.remove('r$itemId') && mounted) { _updateLineRate(itemId); }
    }
  }

  Future<void> _toggleRates(bool v) async {
    try {
      await Supabase.instance.client.from('purchase_orders')
          .update({'show_rates': v, 'updated_at': DateTime.now().toUtc().toIso8601String()})
          .eq('id', _detail['id']);
      setState(() { _detail['show_rates'] = v; });
      _syncLineCtrls();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  // Inline edit of an existing line's ordered qty. Allowed while lines are
  // editable (no GRN, not voided). Like add/delete, it clears approval.
  Future<void> _updateLineQty(String itemId) async {
    if (!_canEditLines) return;
    final c = _lineQtyCtrls[itemId];
    final qty = double.tryParse(c?.text.trim() ?? '') ?? -1;
    _lineTimers.remove('q$itemId')?.cancel();
    final cur = _persistedQty[itemId] ?? (_items.firstWhere((i) => i['id'] == itemId, orElse: () => <String, dynamic>{})['quantity_ordered'] as num?)?.toDouble();
    if (qty <= 0) {
      _showSnack('Qty must be > 0');
      if (cur != null) {
        c?.text = cur.toStringAsFixed(cur % 1 == 0 ? 0 : 2);
        final i0 = _items.indexWhere((i) => i['id'] == itemId);
        if (i0 >= 0 && mounted) setState(() => _items[i0]['quantity_ordered'] = cur);
      }
      return;
    }
    if (cur != null && cur == qty) { _persistedQty.remove(itemId); return; } // unchanged — no write, no approval reset
    if (_lineSaving.contains('q$itemId')) { _lineRerun.add('q$itemId'); return; }
    _lineSaving.add('q$itemId');
    final lineName = (_items.firstWhere((i) => i['id'] == itemId, orElse: () => <String, dynamic>{})['products']?['name'] as String?) ?? 'Line';
    String q0(double? v) => v == null ? '—' : v.toStringAsFixed(v % 1 == 0 ? 0 : 2);
    try {
      await Supabase.instance.client.from('purchase_order_items')
          .update({'quantity_ordered': qty}).eq('id', itemId);
      _persistedQty[itemId] = qty;
      if (mounted) {
        setState(() {
        final idx = _items.indexWhere((i) => i['id'] == itemId);
        if (idx >= 0) _items[idx]['quantity_ordered'] = qty;
      });
      }
      await _logAudit(_detail['id'] as String, 'line_edited', '$lineName: qty ${q0(cur)} → ${q0(qty)}');
      await _resetApprovalIfNeeded(why: 'qty of $lineName changed ${q0(cur)} → ${q0(qty)}');
    } catch (e) {
      // Not saved: put the line (and the total) back to what is saved.
      final idx = _items.indexWhere((i) => i['id'] == itemId);
      if (idx >= 0 && cur != null) {
        if (mounted) setState(() => _items[idx]['quantity_ordered'] = cur);
        c?.text = cur.toStringAsFixed(cur % 1 == 0 ? 0 : 2);
      }
      _showSnack(friendlyError('That did not save', e));
    } finally {
      _lineSaving.remove('q$itemId');
      if (_lineRerun.remove('q$itemId') && mounted) { _updateLineQty(itemId); }
    }
  }

  /// voucher id -> has it been saved (confirmed) at least once? Until then it is a draft being typed and its
  /// line edits are not put in the trail (see voucher_audit_policy.dart).
  final Map<String, bool> _savedCache = {};

  Future<bool> _isSaved(String id) async {
    final cached = _savedCache[id];
    if (cached != null) return cached;
    final st = _detail['id'] == id ? _detail['status'] as String? : null;
    if (st != null && st != 'draft') return _savedCache[id] = true;
    try {
      final r = await Supabase.instance.client.from('voucher_audit_log').select('id')
          .eq('voucher_id', id).eq('action', 'confirmed').limit(1);
      return _savedCache[id] = (r as List).isNotEmpty;
    } catch (_) {
      return true; // cannot tell: record as before
    }
  }

  Future<void> _logAudit(String id, String action, String? details) async {
    if (isDraftNoise(action) && !(await _isSaved(id))) return;
    await _writeAudit(id, action, details);
  }

  Future<void> _writeAudit(String id, String action, String? details, {DateTime? at, String? by}) async {
    try {
      await Supabase.instance.client.from('voucher_audit_log').insert({
        'id': uniqueId('val'),
        'org_id': _orgId, 'voucher_id': id, 'voucher_type': 'PO',
        'action': action, 'details': details, 'performed_by': by ?? ref.read(currentUserProvider)?.id,
        'performed_at': (at ?? DateTime.now()).toUtc().toIso8601String(),
      });
      if (mounted) setState(() => _auditRefresh++);
    } catch (e) { print('[Audit PO] $e'); }
  }

  /// Creates a draft PO (supplier pick + insert + detail load) and returns its
  /// id, or null if cancelled/failed. The detail load is AWAITED so callers
  /// (notably the Low Stock seed flow) can add lines immediately after.
  Future<String?> _createNew() async {
    final orgId = _orgId; final branchId = _branchId;
    if (orgId == null || branchId == null) { _showSnack('Select a branch first'); return null; }
    final picked = await showDialog<Map<String, dynamic>?>(context: context, builder: (_) => _SupplierPickDialog(suppliers: _suppliers));
    if (picked == null) return null;
    setState(() => _detailLoading = true);
    SavingOverlay.show(context, label: 'Creating…');
    try {
      final year = DateTime.now().year;
      final nextNum = await Supabase.instance.client.rpc('next_voucher_number', params: {'p_org_id': orgId, 'p_branch_id': branchId, 'p_type': 'PO', 'p_year': year});
      final vNum = '${await VoucherPrefix.of(orgId)}PO-$year-${nextNum.toString().padLeft(4, '0')}';
      final poId = 'po_${DateTime.now().millisecondsSinceEpoch}';
      await Supabase.instance.client.from('purchase_orders').insert({
        'id': poId, 'org_id': orgId, 'branch_id': branchId,
        'voucher_number': vNum, 'voucher_date': DateFormat('yyyy-MM-dd').format(DateTime.now()),
        'supplier_id': picked['id'], 'status': 'draft', 'is_locked': false,
        'created_by': ref.read(currentUserProvider)?.id,
      });
      await _logAudit(poId, 'created', 'PO $vNum created');
      _showSnack('$vNum created — add items below');
      await _loadList();
      await _loadDetail(poId);
      return poId;
    } catch (e) { setState(() => _detailLoading = false); _showSnack(friendlyError('That did not save', e)); return null; }
    finally { SavingOverlay.hide(); }
  }

  Future<bool> _addItem() async {
    if (!_canEditLines) { _showSnack('Cannot add: an active GRN exists against this PO. Void the GRN first.'); return false; }
    if (_addProductId == null || _addUomId == null) { _showSnack('Select product and UOM'); return false; }
    if (_items.any((i) => i['product_id'] == _addProductId)) { _showSnack('Already added'); return false; }
    final qty = double.tryParse(_addQtyCtrl.text.trim()) ?? 0;
    if (qty <= 0) { _showSnack('Qty must be > 0'); return false; }
    final prod = _products.firstWhere((p) => p['id'] == _addProductId, orElse: () => {});
    final uom  = _uoms.firstWhere((u) => u['id'] == _addUomId, orElse: () => {});
    final itemId = 'poi_${DateTime.now().microsecondsSinceEpoch}';
    try {
      final initialCost = _showRates ? (_prodCost[_addProductId] ?? 0) : 0;
      final row = {
        'id': itemId, 'purchase_order_id': _detail['id'],
        'product_id': _addProductId, 'uom_id': _addUomId,
        'quantity_ordered': qty, 'quantity_received': 0, 'unit_cost': initialCost,
      };
      try {
        await Supabase.instance.client.from('purchase_order_items').insert(row);
      } on PostgrestException catch (pe) {
        // A 42501 here is nearly always the auth token mid-refresh — one quiet
        // retry absorbs the blink instead of surfacing a scary RLS error.
        if (pe.code != '42501') rethrow;
        await Future.delayed(const Duration(milliseconds: 400));
        await Supabase.instance.client.from('purchase_order_items').insert(row);
      }
      setState(() {
        _items.add({'id': itemId, 'product_id': _addProductId, 'uom_id': _addUomId,
          'quantity_ordered': qty, 'quantity_received': 0, 'unit_cost': initialCost,
          'products': {'name': prod['name'], 'sku': prod['sku']}, 'uoms': {'abbreviation': uom['abbreviation']}});
        _addProductId = null; _addUomId = null; _addQtyCtrl.text = '1';
        _syncLineCtrls();
      });
      await _logAudit(_detail['id'] as String, 'line_added',
          'Added ${prod['name'] ?? 'item'} × ${qty.toStringAsFixed(qty % 1 == 0 ? 0 : 2)} ${uom['abbreviation'] ?? ''}'.trim());
      await _resetApprovalIfNeeded(why: 'a line was added (${prod['name'] ?? 'item'})');
      return true;
    } catch (e) { _showSnack(friendlyError('That did not save', e)); return false; }
  }

  // Open the product picker (keyboard nav), set product + default UOM, then
  // focus Qty. Shared by the "+ Add product" tap and the Enter loop.
  Future<bool> _pickAddProduct() async {
    if (!_canEditLines) { _showSnack('Cannot add: an active GRN exists against this PO. Void the GRN first.'); return false; }
    final p = await pickProduct(context, _visibleProducts, title: 'Add product');
    if (p == null || p.isEmpty) return false;
    setState(() {
      _addProductId = p['id'] as String?;
      _addUomId = p['base_uom_id'] as String?;
      _addQtyCtrl.text = '1';
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _addQtyCtrl.selection = TextSelection(baseOffset: 0, extentOffset: _addQtyCtrl.text.length);
      _addQtyFocus.requestFocus();
    });
    return true;
  }

  // Enter on Qty: add the line, then reopen the picker for the next product.
  Future<void> _addItemAndPickNext() async {
    final ok = await _addItem();
    if (!ok) return;
    await Future.delayed(const Duration(milliseconds: 50));
    if (!mounted) return;
    await _pickAddProduct();
  }

  Future<void> _deleteItem(String itemId) async {
    if (!_canEditLines) { _showSnack('Cannot remove: an active GRN exists against this PO. Void the GRN first.'); return; }
    try {
      final gone = _items.firstWhere((i) => i['id'] == itemId, orElse: () => <String, dynamic>{});
      await Supabase.instance.client.from('purchase_order_items').delete().eq('id', itemId);
      setState(() => _items.removeWhere((i) => i['id'] == itemId));
      _syncLineCtrls();
      final gName = (gone['products']?['name'] as String?) ?? 'item';
      final gQty = (gone['quantity_ordered'] as num?)?.toDouble();
      await _logAudit(_detail['id'] as String, 'line_removed',
          'Removed $gName${gQty == null ? '' : ' (qty ${gQty.toStringAsFixed(gQty % 1 == 0 ? 0 : 2)})'}');
      await _resetApprovalIfNeeded(why: 'a line was removed ($gName)');
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _confirmOrder() async {
    if (_items.isEmpty) { _showSnack('Add at least one item before confirming'); return; }
    final userId = ref.read(currentUserProvider)?.id;
    // Re-submitting a rejected PO counts as acknowledging the rejection.
    if (_rejectUnacked) await _acknowledgeRejection(silent: true);
    try {
      await Supabase.instance.client.from('purchase_orders').update({
        'status': 'ordered',
        'is_locked': true,
        'locked_by': userId, 'locked_at': DateTime.now().toUtc().toIso8601String(),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      final poId = _detail['id'] as String;
      if (!await _isSaved(poId)) {
        // The first save: the trail starts here. The draft's creation is recorded now, at the time it was
        // really created, then the confirmation.
        await _writeAudit(poId, 'created', 'PO ${_detail['voucher_number']} created',
            at: DateTime.tryParse('${_detail['created_at'] ?? ''}'), by: _detail['created_by'] as String?);
        _savedCache[poId] = true;
      }
      await _logAudit(poId, 'confirmed', 'PO confirmed and locked - ${_items.length} line${_items.length == 1 ? '' : 's'}');
      _showSnack('Purchase Order confirmed');
      ref.invalidate(poPendingApprovalCountProvider);
      _loadDetail(_detail['id'] as String);
      _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _toggleLock() async {
    if (!_isLocked && _items.isEmpty) { _showSnack('This voucher has no products. Add at least one product first.'); return; }
    if (_isLocked && !_canUnlock) { _showSnack('Only admins can unlock'); return; }
    final newLocked = !_isLocked;
    final userId = ref.read(currentUserProvider)?.id;
    try {
      await Supabase.instance.client.from('purchase_orders').update({
        'is_locked': newLocked, 'locked_by': newLocked ? userId : null,
        'locked_at': newLocked ? DateTime.now().toUtc().toIso8601String() : null,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, newLocked ? 'locked' : 'unlocked', null);
      _showSnack(newLocked ? 'Locked' : 'Unlocked');
      ref.invalidate(poPendingApprovalCountProvider);
      _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _delete() async {
    if (!_canDelete) return;
    try {
      final grns = await Supabase.instance.client.from('purchase_grns').select('id,voucher_number').eq('po_id', _detail['id'] as String);
      if ((grns as List).isNotEmpty) { _showSnack('Cannot delete: GRN ${grns.first['voucher_number']} exists. Void the PO instead.'); return; }
    } catch (e) { _showSnack(friendlyError('Could not check', e)); return; }
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Delete Purchase Order?'),
      content: Text('Delete ${_detail['voucher_number']}? Cannot be undone.'),
      actions: [TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger), onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Delete'))],
    ));
    if (ok != true) return;
    try {
      await _logAudit(_detail['id'] as String, 'deleted', 'PO ${_detail['voucher_number']} deleted');
      await Supabase.instance.client.from('purchase_order_items').delete().eq('purchase_order_id', _detail['id']);
      await Supabase.instance.client.from('purchase_orders').delete().eq('id', _detail['id']);
      _showSnack('Deleted');
      setState(() { _selectedId = null; _detail = {}; _items = []; });
      _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _reject() async {
    if (!_approvalRequired) { _showSnack('Rejection needs the PO approval flow to be ON (Admin Settings).'); return; }
    if (!_canApprove) { _showSnack('You do not have permission to reject.'); return; }
    final ctrl = TextEditingController();
    final reason = await showDialog<String>(
      context: context,
      builder: (dlg) => StatefulBuilder(builder: (dlg, setD) => AlertDialog(
        title: Text('Reject ${_detail['voucher_number'] ?? 'Purchase Order'}'),
        content: SizedBox(
          width: 420,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('The PO goes back to its creator as a draft. They are notified with your reason and must acknowledge it.',
                style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl, autofocus: true, minLines: 3, maxLines: 6,
              onChanged: (_) => setD(() {}),
              decoration: const InputDecoration(labelText: 'Reason for rejection *', border: OutlineInputBorder()),
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(dlg, rootNavigator: true).pop(), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger),
            onPressed: ctrl.text.trim().isEmpty ? null : () => Navigator.of(dlg, rootNavigator: true).pop(ctrl.text.trim()),
            child: const Text('Reject'),
          ),
        ],
      )),
    );
    if (reason == null || reason.isEmpty) return;
    final u = ref.read(currentUserProvider);
    final now = DateTime.now().toUtc().toIso8601String();
    SavingOverlay.show(context, label: 'Rejecting…');
    try {
      await Supabase.instance.client.from('purchase_orders').update({
        'rejected_at': now, 'rejected_by': u?.id, 'rejected_by_name': u?.name,
        'reject_reason': reason, 'reject_ack_at': null, 'reject_ack_by': null,
        // Back to the creator as an editable draft.
        'is_locked': false, 'locked_by': null, 'locked_at': null, 'status': 'draft',
        'updated_at': now,
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'rejected', 'Rejected by ${u?.name ?? ''}: $reason');
      _showSnack('Purchase Order rejected — sent back to its creator');
      ref.invalidate(poPendingApprovalCountProvider);
      ref.invalidate(poRejectedUnackedCountProvider);
      _loadDetail(_detail['id'] as String);
      _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
    finally { SavingOverlay.hide(); }
  }

  Future<void> _acknowledgeRejection({bool silent = false}) async {
    final u = ref.read(currentUserProvider);
    final now = DateTime.now().toUtc().toIso8601String();
    try {
      await Supabase.instance.client.from('purchase_orders').update({
        'reject_ack_at': now, 'reject_ack_by': u?.id, 'updated_at': now,
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'rejection_acknowledged',
          'Rejection acknowledged by ${u?.name ?? ''}${silent ? ' (on re-submit)' : ''}');
      _detail['reject_ack_at'] = now;
      ref.invalidate(poRejectedUnackedCountProvider);
      if (!silent) {
        _showSnack('Rejection acknowledged');
        _loadDetail(_detail['id'] as String);
        _loadList();
      }
    } catch (e) { if (!silent) _showSnack(friendlyError('That did not save', e)); }
  }

  Widget _rejectionBanner() {
    final at = DateTime.tryParse('${_detail['rejected_at']}')?.toLocal();
    final acked = _detail['reject_ack_at'] != null;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
      decoration: BoxDecoration(color: Colors.red.withOpacity(0.06), borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.red.withOpacity(0.35))),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(Icons.cancel_outlined, size: 18, color: Colors.red.shade700),
        const SizedBox(width: 10),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Rejected by ${_detail['rejected_by_name'] ?? '—'}'
              '${at != null ? ' · ${DateFormat(orgTime('d MMM yyyy, HH:mm')).format(at)}' : ''}',
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Colors.red.shade800)),
          const SizedBox(height: 3),
          Text('${_detail['reject_reason'] ?? ''}', style: const TextStyle(fontSize: 13)),
          const SizedBox(height: 4),
          Text(acked
                  ? 'Acknowledged. Fix the PO and click "Confirm Order" to send it for approval again.'
                  : 'Fix the PO and click "Confirm Order" to send it for approval again.',
              style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
        ])),
        if (!acked && _canAckReject)
          Padding(
            padding: const EdgeInsets.only(left: 8),
            child: ElevatedButton.icon(
              icon: const Icon(Icons.done_all, size: 16),
              label: const Text('Acknowledge'),
              style: ElevatedButton.styleFrom(backgroundColor: Colors.red.shade700),
              onPressed: () => _acknowledgeRejection(),
            ),
          ),
      ]),
    );
  }

  Future<void> _approve() async {
    if (_items.isEmpty) { _showSnack('This voucher has no products. Add at least one product first.'); return; }
    if (!_canApprove) { _showSnack('You do not have permission to approve.'); return; }
    final u = ref.read(currentUserProvider);
    SavingOverlay.show(context, label: 'Approving…');
    try {
      await Supabase.instance.client.from('purchase_orders').update({
        'approved_by': u?.id, 'approved_by_name': u?.name,
        'approved_at': DateTime.now().toUtc().toIso8601String(),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'approved', 'Approved by ${u?.name ?? ''}');
      _showSnack('Purchase Order approved');
      ref.invalidate(poPendingApprovalCountProvider);
      _loadDetail(_detail['id'] as String);
      _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
    finally { SavingOverlay.hide(); }
  }

  // Clears approval after any line-item change, forcing re-approval.
  Future<void> _resetApprovalIfNeeded({String? why}) async {
    if (_detail['approved_at'] == null) return;
    final id = _detail['id'] as String;
    final prevBy = _detail['approved_by_name'] as String?;
    try {
      await Supabase.instance.client.from('purchase_orders').update({
        'approved_by': null, 'approved_by_name': null, 'approved_at': null,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', id);
      await _logAudit(id, 'approval_reset',
          '${why == null ? 'PO changed' : why[0].toUpperCase() + why.substring(1)} — approval by ${prevBy ?? 'approver'} cleared, re-approval required');
      setState(() { _detail['approved_by'] = null; _detail['approved_by_name'] = null; _detail['approved_at'] = null; });
      _showSnack('Line changed — approval reset, this PO must be approved again');
      ref.invalidate(poPendingApprovalCountProvider);
    } catch (e) { _showSnack(friendlyError('Approval reset failed', e)); }
  }

  // Approved POs are voided instead of hard-deleted (keeps the audit record).
  Future<void> _void() async {
    if (!_canDelete) return;
    final reason = await askVoidReason(context,
        docLabel: 'Purchase Order', number: '${_detail['voucher_number'] ?? ''}',
        effect: 'The PO is cancelled and can no longer be received. Any GRN against it must be voided first.');
    if (reason == null) return;
    final id = _detail['id'] as String;
    SavingOverlay.show(context, label: 'Voiding…');
    final err = await runVoidRpc('void_purchase_order', id, ref.read(currentUserProvider)?.id, reason);
    SavingOverlay.hide();
    if (err != null) { _showSnack(err); return; }
    _showSnack('Purchase Order voided');
    ref.invalidate(poPendingApprovalCountProvider);
    _loadDetail(id);
    _loadList();
  }

  // Outstanding = ordered minus received across all lines. Drives the
  // short-close affordance.
  double get _outstandingQty {
    double o = 0;
    for (final it in _items) {
      final ord = (it['quantity_ordered'] as num?)?.toDouble() ?? 0;
      final rec = (it['quantity_received'] as num?)?.toDouble() ?? 0;
      if (ord > rec) o += ord - rec;
    }
    return o;
  }

  // Change the supplier on an open PO (no GRN, not voided) instead of forcing
  // delete + recreate. Clears approval if the PO was already approved.
  Future<void> _changeSupplier() async {
    if (!_canEditLines) {
      _showSnack('Cannot change supplier: an active GRN exists against this PO. Void the GRN first.');
      return;
    }
    final picked = await showDialog<Map<String, dynamic>?>(
        context: context, builder: (_) => _SupplierPickDialog(suppliers: _suppliers));
    if (picked == null) return;
    final oldSup = ((_detail['suppliers'] as Map?)?['name'] as String?) ?? '—';
    try {
      await Supabase.instance.client.from('purchase_orders').update({
        'supplier_id': picked['id'],
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'supplier_changed',
          'Supplier: $oldSup → ${picked['name']}');
      _showSnack('Supplier updated to ${picked['name']}');
      await _resetApprovalIfNeeded(why: 'the supplier changed ($oldSup → ${picked['name']})');
      _loadDetail(_detail['id'] as String);
      _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  // ── Close request flow (SQL 365) ───────────────────────────────────────
  String _rpcError(Object e) => e is PostgrestException ? e.message : friendlyError('That did not save', e);

  Future<String?> _askText({required String title, required String hint, required String label,
      required String action, required Color color}) {
    final ctrl = TextEditingController();
    return showDialog<String>(context: context, builder: (dlg) => StatefulBuilder(builder: (dlg, setD) => AlertDialog(
      title: Text(title),
      content: SizedBox(width: 420, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(hint, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
        const SizedBox(height: 12),
        TextField(controller: ctrl, autofocus: true, minLines: 3, maxLines: 6, onChanged: (_) => setD(() {}),
            decoration: InputDecoration(labelText: label, border: const OutlineInputBorder())),
      ])),
      actions: [
        TextButton(onPressed: () => Navigator.of(dlg, rootNavigator: true).pop(), child: const Text('Cancel')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: color),
            onPressed: ctrl.text.trim().isEmpty ? null : () => Navigator.of(dlg, rootNavigator: true).pop(ctrl.text.trim()),
            child: Text(action)),
      ],
    )));
  }

  Future<void> _requestClose() async {
    final reason = await _askText(
      title: 'Request to close ${_detail['voucher_number'] ?? 'this PO'}',
      hint: 'Only an admin can close (void) a Purchase Order. Your request goes to them with this reason — '
          'they will approve or decline it and you will be notified.',
      label: 'Why should this PO be closed? *', action: 'Send request', color: Colors.deepOrange.shade700);
    if (reason == null || reason.isEmpty) return;
    final id = _detail['id'] as String;
    SavingOverlay.show(context, label: 'Sending…');
    try {
      await Supabase.instance.client.rpc('request_po_close', params: {'p_id': id, 'p_reason': reason});
      _showSnack('Close request sent to admins');
      ref.invalidate(poCloseRequestCountProvider);
      if (mounted) setState(() => _auditRefresh++);
      _loadDetail(id); _loadList();
    } catch (e) { _showSnack(_rpcError(e)); }
    finally { SavingOverlay.hide(); }
  }

  Future<void> _withdrawClose() async {
    final id = _detail['id'] as String;
    SavingOverlay.show(context, label: 'Withdrawing…');
    try {
      await Supabase.instance.client.rpc('withdraw_po_close', params: {'p_id': id});
      _showSnack('Close request withdrawn');
      ref.invalidate(poCloseRequestCountProvider);
      if (mounted) setState(() => _auditRefresh++);
      _loadDetail(id); _loadList();
    } catch (e) { _showSnack(_rpcError(e)); }
    finally { SavingOverlay.hide(); }
  }

  Future<void> _decideClose(bool approve) async {
    final id = _detail['id'] as String;
    String? note;
    if (approve) {
      final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
        title: Text('Close ${_detail['voucher_number'] ?? 'this PO'}?'),
        content: const Text('The PO will be voided and can no longer be received. '
            'The person who asked will be notified.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
          ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger),
              onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Approve & close')),
        ],
      ));
      if (ok != true) return;
    } else {
      note = await _askText(
        title: 'Decline close request',
        hint: 'The PO stays open. ${_detail['close_req_by_name'] ?? 'The requester'} will be notified with your reason.',
        label: 'Reason for declining *', action: 'Decline', color: AppTheme.danger);
      if (note == null || note.isEmpty) return;
    }
    SavingOverlay.show(context, label: approve ? 'Closing…' : 'Declining…');
    try {
      await Supabase.instance.client.rpc('decide_po_close',
          params: {'p_id': id, 'p_approve': approve, 'p_note': note});
      _showSnack(approve ? 'PO closed (voided)' : 'Close request declined');
      ref.invalidate(poCloseRequestCountProvider);
      ref.invalidate(poPendingApprovalCountProvider);
      if (mounted) setState(() => _auditRefresh++);
      _loadDetail(id); _loadList();
    } catch (e) { _showSnack(_rpcError(e)); }
    finally { SavingOverlay.hide(); }
  }

  Widget _closeRequestBanner() {
    final pending = _closeReqPending;
    final at = DateTime.tryParse('${_detail['close_req_at'] ?? ''}')?.toLocal();
    final decidedAt = DateTime.tryParse('${_detail['close_req_decided_at'] ?? ''}')?.toLocal();
    final me = ref.read(currentUserProvider)?.id;
    final isRequester = me != null && me == _detail['close_req_by'];
    final c = pending ? Colors.deepOrange : Colors.blueGrey;
    String fmt(DateTime d) => DateFormat(orgTime('d MMM yyyy, HH:mm')).format(d);
    final buttons = <Widget>[
      if (pending && _isAdmin) ...[
        OutlinedButton(onPressed: () => _decideClose(false),
            style: OutlinedButton.styleFrom(foregroundColor: AppTheme.danger), child: const Text('Decline')),
        ElevatedButton.icon(icon: const Icon(Icons.check, size: 16), label: const Text('Approve & close'),
            style: ElevatedButton.styleFrom(backgroundColor: Colors.deepOrange.shade700), onPressed: () => _decideClose(true)),
      ] else if (pending && isRequester)
        TextButton(onPressed: _withdrawClose, child: const Text('Withdraw')),
    ];
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
      decoration: BoxDecoration(color: c.withOpacity(0.06), borderRadius: BorderRadius.circular(8),
          border: Border.all(color: c.withOpacity(0.35))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(pending ? Icons.outbox_outlined : Icons.do_not_disturb_on_outlined, size: 18, color: c.shade700),
          const SizedBox(width: 10),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(pending
                    ? 'Close requested by ${_detail['close_req_by_name'] ?? '—'}${at != null ? ' · ${fmt(at)}' : ''}'
                    : 'Close request declined by ${_detail['close_req_decided_by_name'] ?? '—'}'
                        '${decidedAt != null ? ' · ${fmt(decidedAt)}' : ''}',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: c.shade800)),
            const SizedBox(height: 3),
            Text(pending ? '${_detail['close_req_reason'] ?? ''}' : '${_detail['close_req_decline_reason'] ?? ''}',
                style: const TextStyle(fontSize: 13)),
            const SizedBox(height: 4),
            Text(pending
                    ? (_isAdmin ? 'Approve to void this PO, or decline with a reason.' : 'Waiting for an admin to approve or decline.')
                    : 'Asked by ${_detail['close_req_by_name'] ?? '—'}: ${_detail['close_req_reason'] ?? ''}',
                style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
          ])),
        ]),
        if (buttons.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8),
            child: Align(alignment: Alignment.centerRight, child: Wrap(spacing: 8, runSpacing: 6, children: buttons))),
      ]),
    );
  }

  // Short-close: the vendor order is finished but less arrived than ordered.
  // Marks the PO received (closed) so the outstanding qty stops hanging in the
  // pending/open views. No inventory effect — only GRNs move stock.
  Future<void> _shortClose() async {
    final out = _outstandingQty;
    if (out <= 0) { _showSnack('Nothing outstanding to close.'); return; }
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Close remaining quantity?'),
      content: Text('${_trimQty(out)} unit(s) ordered but not received will be '
          'closed off — ${_detail['voucher_number']} will be marked fully received '
          'and the pending qty will no longer show. This does not affect stock.'),
      actions: [
        TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: Colors.orange.shade800),
            onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Close remaining')),
      ],
    ));
    if (ok != true) return;
    try {
      await Supabase.instance.client.from('purchase_orders').update({
        'status': 'received',
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'short_closed',
          'Short-closed: ${_trimQty(out)} outstanding unit(s) dropped');
      _showSnack('PO closed — remaining qty dropped');
      ref.invalidate(poPendingApprovalCountProvider);
      _loadDetail(_detail['id'] as String);
      _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  String _trimQty(double q) => q % 1 == 0 ? q.toStringAsFixed(0) : q.toStringAsFixed(2);

  String? _footerWithApproval(String? base) {
    final name = _detail['approved_by_name'] as String?;
    final at = _detail['approved_at'] != null
        ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(_detail['approved_at'] as String).toLocal()) : null;
    if (name == null || at == null) return base;
    final line = 'Approved by $name on $at';
    return (base == null || base.isEmpty) ? line : '$base\n$line';
  }

  /// Autosaved remark. When "Copy to next vouchers" is on, GRNs and invoices of this PO that are still
  /// open follow it (same as the sales flow, where the order's remark follows the DO and invoice).
  Future<void> _autoSaveRemarks(String? text) async {
    final id = _detail['id'] as String?;
    if (id == null) return;
    final db = Supabase.instance.client;
    await db.from('purchase_orders').update({'remarks': text, 'copy_remarks': _copyRemarks}).eq('id', id);
    _detail['remarks'] = text ?? '';
    _detail['copy_remarks'] = _copyRemarks;
    if (_copyRemarks) {
      try { await db.from('purchase_grns').update({'remarks': text}).eq('po_id', id).eq('is_locked', false); } catch (_) {}
      try { await db.from('purchase_invoices').update({'remarks': text}).eq('po_id', id).eq('is_locked', false); } catch (_) {}
    }
  }

  Future<void> _saveRemarks() async {
    final id = _detail['id'] as String?;
    if (id == null) return;
    try {
      await Supabase.instance.client.from('purchase_orders').update({
        'remarks': _remarksCtrl.text.trim().isEmpty ? null : _remarksCtrl.text.trim(),
        'copy_remarks': _copyRemarks,
      }).eq('id', id);
      _detail['remarks'] = _remarksCtrl.text.trim();
      _detail['copy_remarks'] = _copyRemarks;
      if (mounted) _showSnack('Remarks saved');
    } catch (e) { _showSnack(friendlyError('Could not save remarks', e)); }
  }

  Future<void> _print() async {
    final user = ref.read(currentUserProvider);
    final showRates = _showRates;
    final lines = _isDraft ? <VoucherLine>[] : _items.map((it) {
      final qty = (it['quantity_ordered'] as num?)?.toDouble() ?? 0;
      final rate = _effRate(it);
      final desc = (it['description'] as String?)?.trim();
      final baseName = it['products']?['name'] as String? ?? '-';
      return VoucherLine(
        product: (desc != null && desc.isNotEmpty) ? '$baseName — $desc' : baseName,
        sku: it['products']?['sku'] as String?,
        uom: it['uoms']?['abbreviation'] as String?,
        qty: qty,
        unitPrice: showRates ? rate : null,
        lineTotal: showRates ? qty * rate : null,
      );
    }).toList();
    final sup = _detail['suppliers'] as Map?;
    await VoucherPdf.printVoucher(
      watermark: VoucherPdf.docMark(_detail),
      voucherNumber: _detail['voucher_number'] as String? ?? '-',
      voucherTypeLabel: 'Purchase Order',
      orgName: user?.orgName ?? 'Opstation',
      branchName: _detail['branches']?['name'] as String?,
      date: _detail['voucher_date'] != null ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : null,
      customerOrSupplier: sup?['name'] as String? ?? '-',
      customerAddress: sup?['address'] as String?,
      customerContact: sup?['contact_person'] as String?,
      customerPhone: (sup?['contact_number'] ?? sup?['phone']) as String?,
      lines: lines,
      grandTotal: (showRates && !_isDraft) ? _grandTotal : null,
      remarks: (_detail['remarks'] as String?)?.trim().isNotEmpty == true ? _detail['remarks'] as String? : null,
      preparedBy: _meta.preparedBy,
      createdAt: _detail['created_at'] != null
          ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(_detail['created_at'] as String).toLocal())
          : null,
      footerNote: _footerWithApproval(_meta.purchaseFooterNote ?? _meta.footerNote),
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
          ? const Center(child: Text('Select or create a Purchase Order', style: TextStyle(fontSize: 16, color: AppTheme.textSecondary)))
          : _buildDetail(),
    ));
  }

  Widget _buildList() {
    final q = _search.toLowerCase().trim();
    final filtered = _pos.where((r) {
      final matchSearch = matchesQuery('${r['voucher_number'] ?? ''} ${r['suppliers']?['name'] ?? ''}', q);
      final disp = poDisplayStatus(r);
      final matchFilter = _filter == 'all'
          || (_filter == 'pending' && _poIsPending(r, _orgApprovalRequired))
          || (_filter == 'approved' && disp == 'Approved')
          || (_filter == 'open' && (disp == 'Ordered' || disp == 'Approved'))
          || (_filter == 'partial' && disp == 'Partially Received')
          || (_filter == 'received' && disp == 'Received')
          || (_filter == 'invoiced' && disp == 'Invoiced')
          || (_filter == 'voided' && disp == 'Voided')
          || (_filter == 'rejected' && disp == 'Rejected')
          || (_filter == 'closereq' && _closeReqIds.contains(r['id']));
      return matchSearch && matchFilter;
    }).toList();
    // Same rules as the list filter above, so a pill's number is exactly what
    // you get when you tap it (search text ignored).
    bool inFilter(Map<String, dynamic> r, String f) {
      final disp = poDisplayStatus(r);
      switch (f) {
        case 'all': return true;
        case 'pending': return _poIsPending(r, _orgApprovalRequired);
        case 'approved': return disp == 'Approved';
        case 'open': return disp == 'Ordered' || disp == 'Approved';
        case 'partial': return disp == 'Partially Received';
        case 'received': return disp == 'Received';
        case 'invoiced': return disp == 'Invoiced';
        case 'voided': return disp == 'Voided';
        case 'rejected': return disp == 'Rejected';
        case 'closereq': return _closeReqIds.contains(r['id']);
      }
      return false;
    }
    int cnt(String f) => _pos.where((r) => inFilter(r, f)).length;
    return Container(
      decoration: const BoxDecoration(border: Border(right: BorderSide(color: AppTheme.border))),
      child: Column(children: [
        Padding(padding: const EdgeInsets.fromLTRB(20, 24, 20, 12), child: Row(children: [
          const Expanded(child: Text('Purchase Orders', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700))),
          IconButton(icon: const Icon(Icons.add_circle, color: AppTheme.primary, size: 32), onPressed: _createNew, tooltip: 'New PO'),
        ])),
        Padding(padding: const EdgeInsets.symmetric(horizontal: 20), child: TextField(
          decoration: const InputDecoration(hintText: 'Search PO / supplier…', prefixIcon: Icon(Icons.search, size: 18), isDense: true),
          onChanged: (v) => setState(() => _search = v),
        )),
        const SizedBox(height: 8),
        // Wrap (not Row) so all pills stay visible in the narrow list pane.
        Padding(padding: const EdgeInsets.symmetric(horizontal: 20), child: Wrap(runSpacing: 6, children: [
            _PoFilterTab(label: 'All', value: 'all', current: _filter, count: cnt('all'), onTap: (v) => setState(() => _filter = v)),
            const SizedBox(width: 5),
            if (_orgApprovalRequired) ...[
              _PoFilterTab(label: 'Pending', value: 'pending', current: _filter, count: cnt('pending'), urgent: true, onTap: (v) => setState(() => _filter = v)),
              const SizedBox(width: 5),
            ],
            _PoFilterTab(label: 'Open', value: 'open', current: _filter, count: cnt('open'), onTap: (v) => setState(() => _filter = v)),
            const SizedBox(width: 5),
            _PoFilterTab(label: 'Approved', value: 'approved', current: _filter, count: cnt('approved'), onTap: (v) => setState(() => _filter = v)),
            const SizedBox(width: 5),
            _PoFilterTab(label: 'Partially received', value: 'partial', current: _filter, count: cnt('partial'), onTap: (v) => setState(() => _filter = v)),
            const SizedBox(width: 5),
            _PoFilterTab(label: 'Received', value: 'received', current: _filter, count: cnt('received'), onTap: (v) => setState(() => _filter = v)),
            const SizedBox(width: 5),
            _PoFilterTab(label: 'Invoiced', value: 'invoiced', current: _filter, count: cnt('invoiced'), onTap: (v) => setState(() => _filter = v)),
            const SizedBox(width: 5),
            _PoFilterTab(label: 'Rejected', value: 'rejected', current: _filter, count: cnt('rejected'), onTap: (v) => setState(() => _filter = v)),
            const SizedBox(width: 5),
            _PoFilterTab(label: 'Voided', value: 'voided', current: _filter, count: cnt('voided'), onTap: (v) => setState(() => _filter = v)),
            if (_closeReqIds.isNotEmpty) ...[
              const SizedBox(width: 5),
              _PoFilterTab(label: 'Close requested', value: 'closereq', current: _filter, count: _closeReqIds.length, urgent: true,
                  onTap: (v) => setState(() => _filter = v)),
            ],
          ])),
        const SizedBox(height: 12),
        Expanded(child: _listLoading ? const Center(child: BrandSpinner())
            : filtered.isEmpty ? const Center(child: BranchEmptyHint('No POs yet.', style: TextStyle(color: AppTheme.textSecondary)))
            : VoucherSortedList(items: filtered, builder: (vsRows) => ListView.separated(
                itemCount: vsRows.length, separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (_, i) {
                  final r = vsRows[i]; final sel = r['id'] == _selectedId;
                  final status = r['status'] as String? ?? 'draft';
                  final voided = r['voided_at'] != null;
                  return ListTile(dense: true, selected: sel, selectedTileColor: AppTheme.primary.withOpacity(0.06),
                    title: Row(children: [
                      Expanded(child: Text(r['voucher_number'] as String? ?? '-', style: TextStyle(fontWeight: FontWeight.w700, color: sel ? AppTheme.primary : null, decoration: voided ? TextDecoration.lineThrough : null))),
                      if (!voided && _closeReqIds.contains(r['id']))
                        const Padding(padding: EdgeInsets.only(right: 4), child: _PoCloseReqChip()),
                      voided ? const _PoVoidChip() : (_poIsPending(r, _orgApprovalRequired) ? const _PoPendingChip() : _PoStatusBadge(status: poDisplayStatus(r))),
                    ]),
                    subtitle: Text(r['suppliers']?['name'] as String? ?? '-', style: const TextStyle(fontSize: 11)),
                    onTap: () => _loadDetail(r['id'] as String));
                }))),
      ]),
    );
  }

  Widget _buildDetail() {
    if (_detailLoading) return const Center(child: BrandSpinner());
    final sup = _detail['suppliers'] as Map?;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      // Header
      Container(padding: const EdgeInsets.fromLTRB(24, 16, 24, 16),
        decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border))),
        child: LayoutBuilder(builder: (ctx, cons) {
          final narrow = cons.maxWidth < 640;
          final title = Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Text(_detail['voucher_number'] as String? ?? '-', softWrap: false, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
            const Text('Purchase Order', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, letterSpacing: 1.2)),
          ]);
          final actions = <Widget>[
            if (_isDraft && !_isLocked)
              ElevatedButton.icon(icon: const Icon(Icons.check, size: 16), label: const Text('Confirm Order'), onPressed: _confirmOrder),
            if (_isLocked && _approvalRequired && _detail['approved_at'] == null && !_isVoided && _canApprove)
              OutlinedButton.icon(icon: const Icon(Icons.close, size: 16), label: const Text('Reject'),
                  style: OutlinedButton.styleFrom(foregroundColor: AppTheme.danger, side: const BorderSide(color: AppTheme.danger)),
                  onPressed: _reject),
            if (_isLocked && _approvalRequired && _detail['approved_at'] == null && !_isVoided && _canApprove)
              ElevatedButton.icon(icon: const Icon(Icons.verified_outlined, size: 16), label: const Text('Approve'),
                  style: ElevatedButton.styleFrom(backgroundColor: Colors.green), onPressed: _approve),
            // Only offer short-close once at least one GRN exists, and never
            // after the PO is already marked received (short-close flips it to
            // 'received' — offering it again just re-logged the same drop).
            if (_isLocked && !_isVoided && _hasGrn && _outstandingQty > 0 &&
                _detail['status'] != 'invoiced' && _detail['status'] != 'received')
              OutlinedButton.icon(icon: const Icon(Icons.playlist_add_check, size: 16), label: const Text('Close remaining'),
                  style: OutlinedButton.styleFrom(foregroundColor: Colors.orange.shade800), onPressed: _shortClose),
            if (_canRequestClose)
              OutlinedButton.icon(icon: const Icon(Icons.outbox_outlined, size: 16), label: const Text('Request close'),
                  style: OutlinedButton.styleFrom(foregroundColor: Colors.deepOrange.shade700), onPressed: _requestClose),
            if (_canEditDate)
              IconButton(icon: const Icon(Icons.edit_calendar_outlined, color: AppTheme.textSecondary), tooltip: 'Edit date', onPressed: _pickDate),
            if (!_isDraft || !_isLocked || _canUnlock)
              IconButton(icon: Icon(_isLocked ? Icons.lock_open : Icons.lock_outline, color: _isLocked ? Colors.orange : AppTheme.textSecondary),
                  tooltip: _isLocked ? 'Unlock (admin)' : 'Lock', onPressed: _toggleLock),
            IconButton(icon: const Icon(Icons.print_outlined, color: AppTheme.textSecondary), tooltip: 'Print', onPressed: _print),
            if (_canDelete && !_isVoided)
              deleteOrVoidButton(draft: _isUnsubmittedDraft, onDelete: _delete, onVoid: _void),
          ];
          if (narrow) {
            return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              title,
              const SizedBox(height: 10),
              Wrap(spacing: 6, runSpacing: 6, children: actions),
            ]);
          }
          return Row(children: [
            Expanded(child: title),
            for (final a in actions) Padding(padding: const EdgeInsets.only(left: 8), child: a),
          ]);
        }),
      ),
      Expanded(child: SingleChildScrollView(padding: EdgeInsets.all(context.isMobile ? 12 : 24), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 12, runSpacing: 8, children: [
          Row(mainAxisSize: MainAxisSize.min, children: [
            _PoChip(label: 'Supplier', value: sup?['name'] as String? ?? '-'),
            if (_canEditLines)
              IconButton(
                icon: const Icon(Icons.edit_outlined, size: 15, color: AppTheme.textSecondary),
                tooltip: 'Change supplier',
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.only(left: 2),
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                onPressed: _changeSupplier),
          ]),
          _PoChip(label: 'Date', value: _detail['voucher_date'] != null ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : '-'),
          _PoChip(label: 'Branch', value: _detail['branches']?['name'] as String? ?? '-'),
          _PoChip(label: 'Status', value: poDisplayStatus(_detail)),
          if (_approvalRequired && _isLocked)
            _PoChip(label: 'Approval', value: _detail['approved_at'] != null
                ? 'Approved · ${_detail['approved_by_name'] ?? ''}'
                : 'Pending approval'),
          if (_isLocked) const _PoLockedChip(),
          if (_isVoided) const _PoVoidChip(),
        ]),
        if (_isVoided) Padding(padding: const EdgeInsets.only(top: 12), child: VoidedBanner(_detail)),
        if (sup != null) _PoInfoStrip(
          address: sup['address'] as String?,
          contact: sup['contact_person'] as String?,
          phone: (sup['contact_number'] ?? sup['phone']) as String?,
          ntn: sup['ntn'] as String?,
          preparedBy: _meta.preparedBy,
        ),
        const SizedBox(height: 20),
        if (_isRejected) _rejectionBanner(),
        if (_closeReqPending || (_detail['close_req_status'] == 'declined' && !_isVoided)) _closeRequestBanner(),
        if (_isDraft && !_isLocked)
          Container(margin: const EdgeInsets.only(bottom: 12), padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(color: Colors.blue.withOpacity(0.07), borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.blue.withOpacity(0.25))),
            child: const Row(children: [Icon(Icons.info_outline, size: 15, color: Colors.blue), SizedBox(width: 8),
              Expanded(child: Text('Add items, then click "Confirm Order" to lock this PO for GRN creation.', style: TextStyle(fontSize: 12, color: Colors.blue)))])),
        // Rates toggle (per-PO). Remembered on the document.
        Padding(padding: const EdgeInsets.only(bottom: 10), child: Row(children: [
          Transform.scale(scale: 0.85, child: Switch(value: _showRates, onChanged: _detailLoading ? null : (v) => _toggleRates(v))),
          const SizedBox(width: 4),
          const Text('Show rates', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
          const SizedBox(width: 10),
          if (_showRates) const Expanded(child: Text(
            'Rate defaults to each product\'s cost price and is editable per line. It prints unit price, amount and grand total on the PO.',
            style: TextStyle(fontSize: 11, color: AppTheme.textSecondary))),
        ])),
        // Items table
        Container(decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
          child: Column(children: [
            Container(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              decoration: const BoxDecoration(color: AppTheme.background, borderRadius: BorderRadius.vertical(top: Radius.circular(8))),
              child: Row(children: [
                const Expanded(flex: 5, child: Text('Product', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary))),
                const Expanded(flex: 2, child: Text('UOM', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary))),
                const Expanded(flex: 2, child: Text('Qty Ordered', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary), textAlign: TextAlign.right)),
                if (_showRates) ...[
                  const Expanded(flex: 2, child: Text('Rate', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary), textAlign: TextAlign.right)),
                  const Expanded(flex: 2, child: Text('Amount', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary), textAlign: TextAlign.right)),
                ],
                const SizedBox(width: 44),
              ])),
            const Divider(height: 1),
            if (_items.isEmpty) const Padding(padding: EdgeInsets.symmetric(vertical: 20),
              child: Text('No items — add below', style: TextStyle(color: AppTheme.textSecondary))),
            ..._items.map((it) {
              final qty = (it['quantity_ordered'] as num?)?.toDouble() ?? 0;
              return Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Row(children: [
                  Expanded(flex: 5, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(it['products']?['name'] as String? ?? '-', style: const TextStyle(fontSize: 13)),
                    if (it['products']?['sku'] != null) Text(it['products']!['sku'] as String, style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
                    if (!_isDraft) Builder(builder: (_) {
                      final ord = (it['quantity_ordered'] as num?)?.toDouble() ?? 0;
                      final rec = (it['quantity_received'] as num?)?.toDouble() ?? 0;
                      final full = ord > 0 && rec >= ord;
                      final c = rec <= 0 ? AppTheme.textSecondary : (full ? AppTheme.success : Colors.orange.shade800);
                      return Padding(padding: const EdgeInsets.only(top: 2), child: Text(
                        full ? 'Received ${_trimQty(rec)} of ${_trimQty(ord)} ✓'
                             : 'Received ${_trimQty(rec)} of ${_trimQty(ord)}',
                        style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: c)));
                    }),
                    if (_isFreeText(it)) Padding(padding: const EdgeInsets.only(top: 4, right: 8),
                      child: _canEditLines
                        ? TextField(
                            controller: _lineDescCtrls[it['id']],
                            style: const TextStyle(fontSize: 12),
                            minLines: 1, maxLines: 2,
                            decoration: const InputDecoration(isDense: true, hintText: 'Describe the item / service…',
                              prefixIcon: Icon(Icons.notes, size: 14),
                              contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                              border: OutlineInputBorder()),
                            onEditingComplete: () => _updateLineDesc(it['id'] as String),
                            onSubmitted: (_) => _updateLineDesc(it['id'] as String),
                          )
                        : Text((it['description'] as String?)?.isNotEmpty == true ? it['description'] as String : '—',
                            style: const TextStyle(fontSize: 12, fontStyle: FontStyle.italic, color: AppTheme.textSecondary))),
                    if (_showStockConsumption || _showFgStock) Builder(builder: (_) {
                      final m = _lineMetrics[it['product_id']];
                      final parts = <String>[];
                      if (_showStockConsumption) {
                        final oh = (m?['on_hand'] as double?) ?? 0;
                        final av = (m?['avg'] as double?) ?? 0;
                        parts.add('On-hand: ${oh.toStringAsFixed(oh % 1 == 0 ? 0 : 1)}');
                        parts.add('3-mo avg: ${av.toStringAsFixed(1)}/mo');
                      }
                      if (_showFgStock) {
                        final fg = m?['fg_on_hand'] as double?;
                        if (fg != null) {
                          final n = (m?['fg_count'] as int?) ?? 1;
                          parts.add('FG on-hand: ${fg.toStringAsFixed(fg % 1 == 0 ? 0 : 1)}'
                              '${n > 1 ? ' ($n FGs)' : ''}');
                        }
                        // No BOM links this raw to a finished good -> show nothing
                        // rather than a misleading zero.
                      }
                      if (parts.isEmpty) return const SizedBox.shrink();
                      // Subtle multi-branch hint: only when other branches hold stock.
                      final byBranch = m?['by_branch'] as Map<String, double>?;
                      final allTotal = byBranch?.values.fold<double>(0, (a, b) => a + b);
                      final here = (m?['on_hand'] as double?) ?? 0;
                      final showAll = _showStockConsumption && byBranch != null && byBranch.isNotEmpty
                          && (allTotal! - here).abs() > 0.0001;
                      return Padding(padding: const EdgeInsets.only(top: 2), child: Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center, children: [
                        Text(parts.join('  ·  '),
                          style: const TextStyle(fontSize: 10, color: AppTheme.primary, fontWeight: FontWeight.w600)),
                        if (showAll) ...[
                          const Text('  ·  ', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
                          Tooltip(
                            message: 'Stock in each branch',
                            child: InkWell(
                              onTap: () => _showBranchStock('${it['products']?['name'] ?? 'Product'}', byBranch),
                              child: Text('All branches: ${_q(allTotal)}',
                                style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary,
                                    fontWeight: FontWeight.w600, decoration: TextDecoration.underline,
                                    decorationStyle: TextDecorationStyle.dotted)),
                            ),
                          ),
                        ],
                      ]));
                    }),
                  ])),
                  Expanded(flex: 2, child: Text(it['uoms']?['abbreviation'] as String? ?? '-', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
                  Expanded(flex: 2, child: _canEditLines
                    ? SizedBox(height: 34, child: TextField(
                        controller: _lineQtyCtrls[it['id'] as String],
                        textAlign: TextAlign.right,
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                        decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6), border: OutlineInputBorder()),
                        textInputAction: TextInputAction.done,
                        onChanged: (v) => _liveEditLine(it['id'] as String, qty: double.tryParse(v.trim())),
                        onSubmitted: (_) => _updateLineQty(it['id'] as String),
                        onEditingComplete: () { FocusScope.of(context).unfocus(); _updateLineQty(it['id'] as String); },
                        onTapOutside: (_) => _updateLineQty(it['id'] as String),
                      ))
                    : Text(qty.toStringAsFixed(qty % 1 == 0 ? 0 : 2), textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w600))),
                  if (_showRates) ...[
                    Expanded(flex: 2, child: _canEditLines
                      ? Padding(padding: const EdgeInsets.only(left: 8), child: SizedBox(height: 34, child: TextField(
                          controller: _lineRateCtrls[it['id'] as String],
                          textAlign: TextAlign.right,
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          style: const TextStyle(fontSize: 13),
                          decoration: const InputDecoration(isDense: true, prefixText: 'Rs ', contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6), border: OutlineInputBorder()),
                          textInputAction: TextInputAction.done,
                          onChanged: (v) => _liveEditLine(it['id'] as String, rate: double.tryParse(v.trim())),
                          onSubmitted: (_) => _updateLineRate(it['id'] as String),
                          onEditingComplete: () { FocusScope.of(context).unfocus(); _updateLineRate(it['id'] as String); },
                          onTapOutside: (_) => _updateLineRate(it['id'] as String),
                        )))
                      : Text(_effRate(it).toStringAsFixed(2), textAlign: TextAlign.right, style: const TextStyle(fontSize: 13))),
                    Expanded(flex: 2, child: Text(money(qty * _effRate(it)), textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13))),
                  ],
                  SizedBox(width: 44, child: _canEditLines ? IconButton(icon: const Icon(Icons.delete_outline, size: 18, color: AppTheme.danger), onPressed: () => _deleteItem(it['id'] as String)) : null),
                ]));
            }),
            if (_items.isNotEmpty) ...[
              const Divider(height: 1),
              Container(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                decoration: const BoxDecoration(color: AppTheme.background),
                child: Row(children: [
                  const Expanded(flex: 5, child: Text('Total', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13))),
                  const Expanded(flex: 2, child: SizedBox()),
                  Expanded(flex: 2, child: Text(_trimQty(_totalQty), textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13))),
                  if (_showRates) ...[
                    const Expanded(flex: 2, child: SizedBox()),
                    Expanded(flex: 2, child: Padding(padding: const EdgeInsets.only(left: 8), child: Text('Rs ${money(_grandTotal)}', textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 14, color: AppTheme.primary)))),
                  ],
                  const SizedBox(width: 44),
                ])),
            ],
            if (_canEditLines) ...[
              const Divider(height: 1),
              Container(color: AppTheme.background, padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Row(children: [
                  Expanded(flex: 5, child: Builder(builder: (ctx) {
                    final sel = _addProductId == null ? null : _products.firstWhere((x) => x['id'] == _addProductId, orElse: () => <String, dynamic>{});
                    final name = (sel == null || sel.isEmpty) ? null : sel['name'] as String?;
                    return InkWell(
                      onTap: () => _pickAddProduct(),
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
                  Expanded(flex: 2, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: DropdownButtonFormField<String>(value: _addUomId, isDense: true, isExpanded: true,
                      decoration: const InputDecoration(hintText: 'UOM', isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 6, vertical: 6)),
                      items: _uoms.map((u) => DropdownMenuItem<String>(value: u['id'] as String, child: Text(u['abbreviation'] as String? ?? '', style: const TextStyle(fontSize: 12)))).toList(),
                      onChanged: (v) => setState(() => _addUomId = v)))),
                  Expanded(flex: 2, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: TextField(controller: _addQtyCtrl, focusNode: _addQtyFocus, decoration: const InputDecoration(hintText: 'Qty', isDense: true), textAlign: TextAlign.right,
                        keyboardType: const TextInputType.numberWithOptions(decimal: true), textInputAction: TextInputAction.done, onSubmitted: (_) => _addItemAndPickNext()))),
                  if (_showRates) ...[
                    const Expanded(flex: 2, child: SizedBox()),
                    const Expanded(flex: 2, child: SizedBox()),
                  ],
                  SizedBox(width: 44, child: IconButton(icon: const Icon(Icons.add_circle, color: AppTheme.primary), tooltip: 'Add', onPressed: () => _addItem())),
                ])),
            ],
          ])),
        const SizedBox(height: 8),
        Align(alignment: Alignment.centerRight, child: Text('${_items.length} item(s)', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
        const SizedBox(height: 16),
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
              key: ValueKey('po-remarks-${_detail['id']}'),
              orgId: _orgId ?? '',
              initial: (_detail['remarks'] as String?) ?? '',
              enabled: !_isVoided,
              hint: 'Remarks (saved as you type; shown on the printed PO)',
              onChanged: (v) => _remarksCtrl.text = v,
              onSave: _autoSaveRemarks,
            ),
            const SizedBox(height: 4),
            Row(children: [
              Checkbox(value: _copyRemarks, visualDensity: VisualDensity.compact,
                  onChanged: _isVoided ? null : (v) { setState(() => _copyRemarks = v ?? false); _autoSaveRemarks(_remarksCtrl.text.trim().isEmpty ? null : _remarksCtrl.text.trim()); }),
              const Expanded(child: Text('Copy to next vouchers (GRN & PI). Leave off to keep their remarks blank.', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
            ]),
          ]),
        ),
        const SizedBox(height: 16),
        _PoAuditTrail(key: ValueKey('audit_${_selectedId}_$_auditRefresh'), voucherId: _selectedId ?? ''),
      ]))),
    ]);
  }
}

class _SupplierPickDialog extends StatefulWidget {
  final List<Map<String, dynamic>> suppliers;
  const _SupplierPickDialog({required this.suppliers});
  @override State<_SupplierPickDialog> createState() => _SupplierPickDialogState();
}
class _SupplierPickDialogState extends State<_SupplierPickDialog> {
  String _q = '';
  @override
  Widget build(BuildContext context) {
    final q = _q.toLowerCase();
    final filtered = widget.suppliers.where((s) => matchesQuery('${s['name'] ?? ''}', q)).toList();
    return AlertDialog(
      title: Text('Select Supplier  ·  ${widget.suppliers.length} total'),
      content: SizedBox(width: 480, height: 440, child: Column(children: [
        TextField(decoration: const InputDecoration(hintText: 'Search supplier…', prefixIcon: Icon(Icons.search, size: 18), isDense: true),
            onChanged: (v) => setState(() => _q = v), autofocus: true),
        const SizedBox(height: 12),
        Expanded(child: filtered.isEmpty
            ? const Center(child: Text('No suppliers.', style: TextStyle(color: AppTheme.textSecondary)))
            : ListView.separated(itemCount: filtered.length, separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (_, i) { final s = filtered[i]; return ListTile(dense: true,
                  title: Text(s['name'] as String? ?? '-', style: const TextStyle(fontWeight: FontWeight.w600)),
                  onTap: () => Navigator.pop(context, s)); })),
      ])),
      actions: [TextButton(onPressed: () => Navigator.pop(context, null), child: const Text('Cancel'))],
    );
  }
}

class _PoInfoStrip extends StatelessWidget {
  final String? address, contact, phone, ntn, preparedBy;
  const _PoInfoStrip({this.address, this.contact, this.phone, this.ntn, this.preparedBy});
  @override
  Widget build(BuildContext context) {
    final tiles = <Widget>[
      if (address != null && address!.trim().isNotEmpty) _t(Icons.location_on_outlined, 'Address', address!),
      if (contact != null && contact!.isNotEmpty) _t(Icons.account_circle_outlined, 'Contact', contact!),
      if (phone != null && phone!.isNotEmpty) _t(Icons.phone_outlined, 'Phone', phone!),
      if (ntn != null && ntn!.isNotEmpty) _t(Icons.badge_outlined, 'NTN', ntn!),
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

class _PoChip extends StatelessWidget {
  final String label, value;
  const _PoChip({required this.label, required this.value});
  @override Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(6), border: Border.all(color: AppTheme.border)),
    child: Row(mainAxisSize: MainAxisSize.min, children: [
      Text('$label: ', style: const TextStyle(color: AppTheme.textSecondary, fontSize: 11)),
      Text(value, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12)),
    ]));
}

class _PoLockedChip extends StatelessWidget {
  const _PoLockedChip();
  @override Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    decoration: BoxDecoration(color: Colors.orange.withOpacity(0.1), borderRadius: BorderRadius.circular(6), border: Border.all(color: Colors.orange.withOpacity(0.4))),
    child: const Row(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.lock_outline, size: 12, color: Colors.orange), SizedBox(width: 4), Text('Locked', style: TextStyle(fontSize: 11, color: Colors.orange, fontWeight: FontWeight.w600))]));
}

class _PoVoidChip extends StatelessWidget {
  const _PoVoidChip();
  @override Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    decoration: BoxDecoration(color: AppTheme.danger.withOpacity(0.1), borderRadius: BorderRadius.circular(6), border: Border.all(color: AppTheme.danger.withOpacity(0.4))),
    child: const Row(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.block, size: 12, color: AppTheme.danger), SizedBox(width: 4), Text('Voided', style: TextStyle(fontSize: 11, color: AppTheme.danger, fontWeight: FontWeight.w600))]));
}

/// Human status shown on the badge/chip and used by the list filters.
/// draft -> Ordered (locked) -> Approved -> Partially Received -> Received ->
/// Invoiced, with Voided taking precedence.
String poDisplayStatus(Map<String, dynamic> r) {
  if (r['voided_at'] != null) return 'Voided';
  // Rejected: sent back to the creator (unlocked) until they re-confirm.
  if (r['rejected_at'] != null && r['is_locked'] != true) return 'Rejected';
  final s = (r['status'] as String?) ?? 'draft';
  if (s == 'received') return 'Received';
  if (s == 'partially_received') return 'Partially Received';
  if (s == 'invoiced') return 'Invoiced';
  if (r['approved_at'] != null) return 'Approved';
  if (s == 'ordered' || r['is_locked'] == true) return 'Ordered';
  return 'Draft';
}

bool _poIsPending(Map<String, dynamic> r, bool orgApprovalRequired) {
  if (!orgApprovalRequired) return false;
  final status = r['status'] as String? ?? '';
  final locked = r['is_locked'] as bool? ?? false;
  return locked && r['approved_at'] == null && r['voided_at'] == null && status != 'received';
}

class _PoCloseReqChip extends StatelessWidget {
  const _PoCloseReqChip();
  @override Widget build(BuildContext context) => Tooltip(message: 'Close requested — waiting for an admin',
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      decoration: BoxDecoration(color: Colors.deepOrange.withOpacity(0.12), borderRadius: BorderRadius.circular(4),
        border: Border.all(color: Colors.deepOrange.withOpacity(0.5))),
      child: Icon(Icons.outbox_outlined, size: 11, color: Colors.deepOrange.shade700)));
}

class _PoPendingChip extends StatelessWidget {
  const _PoPendingChip();
  @override Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
    decoration: BoxDecoration(color: Colors.orange.withOpacity(0.14), borderRadius: BorderRadius.circular(4),
      border: Border.all(color: Colors.orange.withOpacity(0.5))),
    child: const Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(Icons.hourglass_top, size: 10, color: Colors.orange), SizedBox(width: 3),
      Text('Pending', style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: Colors.orange)),
    ]));
}

class _PoStatusBadge extends StatelessWidget {
  final String status;
  const _PoStatusBadge({required this.status});
  @override Widget build(BuildContext context) {
    Color bg; Color fg;
    switch (status) {
      case 'Approved':           bg = AppTheme.primary.withOpacity(0.12);  fg = AppTheme.primary;  break;
      case 'Ordered':            bg = Colors.blue.withOpacity(0.12);       fg = Colors.blue;       break;
      case 'Received':           bg = AppTheme.success.withOpacity(0.12);  fg = AppTheme.success;  break;
      case 'Partially Received': bg = Colors.orange.withOpacity(0.12);     fg = Colors.orange;     break;
      case 'Invoiced':           bg = Colors.purple.withOpacity(0.12);     fg = Colors.purple;     break;
      case 'Voided':             bg = AppTheme.danger.withOpacity(0.12);   fg = AppTheme.danger;   break;
      case 'Rejected':           bg = Colors.red.withOpacity(0.12);         fg = Colors.red.shade700; break;
      default:                   bg = AppTheme.border;                      fg = AppTheme.textSecondary;
    }
    return Container(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(4)),
      child: Text(status, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: fg)));
  }
}

class _PoAuditTrail extends StatelessWidget {
  final String voucherId;
  const _PoAuditTrail({super.key, required this.voucherId});

  Future<List<Map<String, dynamic>>> _load() async {
    final sb = Supabase.instance.client;
    final rows = List<Map<String, dynamic>>.from(await sb.from('voucher_audit_log')
        .select().eq('voucher_id', voucherId).eq('voucher_type', 'PO')
        .order('performed_at', ascending: false).limit(60));
    final ids = rows.map((e) => e['performed_by'] as String?).whereType<String>().toSet().toList();
    final names = <String, String>{};
    if (ids.isNotEmpty) {
      try {
        final us = await sb.from('users').select('id, name').inFilter('id', ids);
        for (final u in us as List) { names[u['id'] as String] = (u['name'] as String?) ?? ''; }
      } catch (_) {}
    }
    for (final e in rows) { e['_by'] = names[e['performed_by'] as String?] ?? ''; }
    return rows;
  }

  Color _color(String action) {
    switch (action) {
      case 'created': case 'saved': return AppTheme.primary;
      case 'confirmed': case 'approved': return AppTheme.success;
      case 'deleted': case 'cancelled': case 'rejected': case 'voided': case 'line_removed': return AppTheme.danger;
      case 'approval_reset': case 'locked': case 'unlocked': return Colors.orange;
      default: return AppTheme.textSecondary;
    }
  }

  @override Widget build(BuildContext context) {
    if (voucherId.isEmpty) return const SizedBox.shrink();
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: _load(),
      builder: (ctx, snap) {
        if (!snap.hasData || snap.data!.isEmpty) {
          return Container(
          margin: const EdgeInsets.only(top: 4), padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
          child: const Row(children: [Icon(Icons.history, size: 14, color: AppTheme.textSecondary), SizedBox(width: 8),
            Text('No activity logged yet', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))]));
        }
        final entries = snap.data!;
        return Container(margin: const EdgeInsets.only(top: 4), padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Audit Trail', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary, letterSpacing: 0.6)),
            const SizedBox(height: 8),
            ...entries.map((e) {
              final action = e['action'] as String? ?? '-';
              final by = e['_by'] as String? ?? '';
              final ts = e['performed_at'] != null ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(e['performed_at'] as String).toLocal()) : '';
              final details = e['details'] as String? ?? '';
              final color = _color(action);
              return Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(Icons.history, size: 13, color: color), const SizedBox(width: 8),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    Text(auditActionLabel(action), style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: color)),
                    if (by.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Flexible(child: Text('by $by', overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
                    ],
                  ]),
                  if (details.isNotEmpty) Text(details, style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
                ])),
                const SizedBox(width: 12),
                Text(ts, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
              ]));
            }),
          ]));
      });
  }
}

class _PoFilterTab extends StatelessWidget {
  final String label, value, current;
  final int? count;
  final bool urgent; // draws the count in red while something is waiting
  final ValueChanged<String> onTap;
  const _PoFilterTab({required this.label, required this.value, required this.current, required this.onTap, this.count, this.urgent = false});
  @override Widget build(BuildContext context) {
    final active = value == current;
    final hot = urgent && (count ?? 0) > 0;
    return GestureDetector(onTap: () => onTap(value), child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(color: active ? AppTheme.primary : AppTheme.background,
        borderRadius: BorderRadius.circular(12), border: Border.all(color: active ? AppTheme.primary : (hot ? const Color(0xFFDC2626) : AppTheme.border))),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Text(label, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600,
            color: active ? Colors.white : AppTheme.textSecondary)),
        if (count != null) ...[
          const SizedBox(width: 5),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
            decoration: BoxDecoration(
              color: active ? Colors.white.withOpacity(0.25) : (hot ? const Color(0xFFDC2626) : AppTheme.border.withOpacity(0.7)),
              borderRadius: BorderRadius.circular(8)),
            child: Text('$count', style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w800,
                color: active || hot ? Colors.white : AppTheme.textSecondary))),
        ],
      ])));
  }
}
