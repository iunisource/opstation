import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/format/money.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/search/text_search.dart';
import '../../../core/layout/main_layout.dart';
import '../../auth/auth_controller.dart';
import '../services/voucher_pdf.dart';
import '../services/customer_discounts.dart';
import '../services/quotation_design.dart';
import '../../../core/pdf/pdf_output.dart';
import 'quotation_brands.dart';
import '../../../core/widgets/product_picker.dart';
import '../../../core/utils/friendly_error.dart';
import '../../../core/widgets/responsive.dart';
import 'package:opstation_web/core/widgets/branch_empty_hint.dart';
import 'package:opstation_web/core/widgets/voucher_sort.dart';
import '../../../core/format/time_format.dart';
import '../services/voucher_prefix.dart';

// ============================================================================
// QUOTATION VOUCHER  (Sales module)
// Non-posting document. No GL, no inventory. Exports to SO(Draft) or POS drawer.
// Catalog products only: every line has a real product_id + uom_id.
// ============================================================================

class ErpQuotationScreen extends ConsumerStatefulWidget {
  const ErpQuotationScreen({super.key});
  @override
  ConsumerState<ErpQuotationScreen> createState() => _ErpQuotationScreenState();
}

class _ErpQuotationScreenState extends ConsumerState<ErpQuotationScreen> {
  final _client = Supabase.instance.client;
  String? orgId;
  String? branchId;

  bool _loading = true;
  bool _saving = false;
  String _statusFilter = 'all';
  String _search = '';

  List<Map<String, dynamic>> _list = [];
  List<Map<String, dynamic>> _products = [];
  List<Map<String, dynamic>> _customers = [];
  List<Map<String, dynamic>> _branches = [];

  // Working document (null = list view, non-null = editing/creating)
  Map<String, dynamic>? _doc;              // header
  List<Map<String, dynamic>> _lines = [];  // working lines

  // Customer discounts (Inventory → Discount Policies), filled into lines.
  Map<String, CustDiscount> _custDisc = {};
  String? _custDiscFor = '\u0000'; // customer the map was loaded for

  /// Keeps [_custDisc] in step with the open quotation's customer (no line
  /// changes — an opened quotation keeps the discounts it was saved with).
  void _ensureCustDisc() {
    if (_doc == null) return;
    final cid = _doc!['customer_id'] as String?;
    if (cid == _custDiscFor) return;
    _custDiscFor = cid;
    WidgetsBinding.instance.addPostFrameCallback((_) => _refreshCustDisc(cid, apply: false));
  }

  Future<void> _refreshCustDisc(String? cid, {required bool apply}) async {
    _custDiscFor = cid;
    final m = await loadCustomerDiscounts(cid);
    if (!mounted || _custDiscFor != cid) return;
    setState(() {
      _custDisc = m;
      if (apply) {
        for (final l in _lines) {
          _applyCustDisc(l, onlyIfEmpty: true);
        }
      }
    });
  }

  /// Fill a line's discount from the customer's policy. A discount typed by
  /// hand is kept; one filled in earlier by a policy follows the customer.
  void _applyCustDisc(Map<String, dynamic> l, {bool onlyIfEmpty = false}) {
    final pid = l['product_id'] as String?;
    final d = pid == null ? null : _custDisc[pid];
    final cur = (l['discount'] as num?)?.toDouble() ?? 0;
    final wasAuto = l['_autoDisc'] == true;
    if (onlyIfEmpty && cur > 0 && !wasAuto) return;
    double? next;
    if (d != null) {
      next = d.percentFor((l['unit_price'] as num?)?.toDouble() ?? 0);
      l['discount_type'] = 'percent';
      l['_autoDisc'] = true;
    } else if (wasAuto) {
      next = 0.0;
      l['_autoDisc'] = false;
    }
    if (next == null) return;
    l['discount'] = next;
    final c = _lineCtl[l];
    if (c != null) {
      (c['discCtrl'] as TextEditingController).text =
          next == next.roundToDouble() ? next.toStringAsFixed(0) : next.toString();
    }
  }

  final _notesCtrl = TextEditingController();
  final _globalDiscCtrl = TextEditingController(text: '0');
  String _globalDiscType = 'fixed'; // fixed | percent
  bool _printCompany = true; // include company name on printed quotation
  List<Map<String, dynamic>> _brands = []; // quotation brands (update 430)
  bool get _isAdmin {
    final r = ref.read(currentUserProvider)?.role;
    return r == WebUserRole.admin || r == WebUserRole.masterAdmin || r == WebUserRole.superAdmin;
  }
  bool _printBranch = true;  // include branch on printed quotation
  bool _printPreparedBy = true; // include prepared-by (username) on printed quotation
  bool _printCustomCompany = false; // show admin-defined custom company name instead
  bool _customCompanyAllowed = false; // admin toggle (org.quotation_custom_company)
  String _customCompanyName = '';     // admin-defined name (org.quotation_custom_company_name)

  // Per-line field controllers + focus nodes, keyed by the line map identity.
  // Enables the Qty→Price→Discount→(reopen picker) Enter chain on each row.
  final Map<Map<String, dynamic>, Map<String, dynamic>> _lineCtl = {};

  // Duplicate-product guard: picking a product that's already on the quotation
  // doesn't add a second line — it jumps to the existing one, highlights it and
  // shows a banner under the lines.
  final _linesScroll = ScrollController();
  Map<String, dynamic>? _dupLine;
  String? _dupMsg;
  Timer? _dupTimer;
  static const double _lineRowH = 45; // approx row height incl. divider, for jumping

  Map<String, dynamic> _ctl(Map<String, dynamic> l) {
    return _lineCtl.putIfAbsent(l, () => {
          'qtyCtrl': TextEditingController(text: (l['quantity'] as num?)?.toString() ?? '1'),
          'priceCtrl': TextEditingController(text: (l['unit_price'] as num?)?.toStringAsFixed(2) ?? '0'),
          'discCtrl': TextEditingController(text: (l['discount'] as num?)?.toString() ?? '0'),
          'gstCtrl': TextEditingController(text: ((l['gst_pct'] as num?) ?? 0) > 0 ? _q(l['gst_pct'] as num) : ''),
          'gstFocus': FocusNode(),
          'qtyFocus': FocusNode(),
          'priceFocus': FocusNode(),
          'discFocus': FocusNode(),
        });
  }

  void _clearAllLineCtl() {
    for (final c in _lineCtl.values) {
      (c['qtyCtrl'] as TextEditingController).dispose();
      (c['priceCtrl'] as TextEditingController).dispose();
      (c['discCtrl'] as TextEditingController).dispose();
      (c['gstCtrl'] as TextEditingController).dispose();
      (c['gstFocus'] as FocusNode).dispose();
      (c['qtyFocus'] as FocusNode).dispose();
      (c['priceFocus'] as FocusNode).dispose();
      (c['discFocus'] as FocusNode).dispose();
    }
    _lineCtl.clear();
  }

  void _disposeLineCtl(Map<String, dynamic> l) {
    final c = _lineCtl.remove(l);
    if (c != null) {
      (c['qtyCtrl'] as TextEditingController).dispose();
      (c['priceCtrl'] as TextEditingController).dispose();
      (c['discCtrl'] as TextEditingController).dispose();
      (c['gstCtrl'] as TextEditingController).dispose();
      (c['gstFocus'] as FocusNode).dispose();
      (c['qtyFocus'] as FocusNode).dispose();
      (c['priceFocus'] as FocusNode).dispose();
      (c['discFocus'] as FocusNode).dispose();
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _boot());
  }

  @override
  void dispose() {
    _dupTimer?.cancel();
    _linesScroll.dispose();
    _notesCtrl.dispose();
    _globalDiscCtrl.dispose();
    for (final c in _lineCtl.values) {
      (c['qtyCtrl'] as TextEditingController).dispose();
      (c['priceCtrl'] as TextEditingController).dispose();
      (c['discCtrl'] as TextEditingController).dispose();
      (c['gstCtrl'] as TextEditingController).dispose();
      (c['gstFocus'] as FocusNode).dispose();
      (c['qtyFocus'] as FocusNode).dispose();
      (c['priceFocus'] as FocusNode).dispose();
      (c['discFocus'] as FocusNode).dispose();
    }
    super.dispose();
  }

  Future<void> _boot() async {
    orgId = ref.read(currentUserProvider)?.orgId;
    branchId = ref.read(selectedBranchProvider)?['id'] as String?;
    await _loadRefs();
    await _loadCustomCompanyConfig();
    if (orgId != null) _brands = await loadQuotationBrands(orgId!);
    await _loadList();
    if (mounted) setState(() => _loading = false);
  }

  // Load the admin-defined custom company name settings from app_config.
  Future<void> _loadCustomCompanyConfig() async {
    if (orgId == null) return;
    try {
      final rows = await Supabase.instance.client
          .from('app_config')
          .select('key, value')
          .eq('org_id', orgId as Object)
          .inFilter('key', ['org.quotation_custom_company', 'org.quotation_custom_company_name']);
      bool allowed = false; String name = '';
      for (final r in (rows as List)) {
        final k = r['key'] as String?; final v = r['value'] as String?;
        if (k == 'org.quotation_custom_company') allowed = v == 'true';
        if (k == 'org.quotation_custom_company_name') name = v ?? '';
      }
      if (mounted) {
        setState(() {
        _customCompanyAllowed = allowed && name.trim().isNotEmpty;
        _customCompanyName = name.trim();
      });
      }
    } catch (_) {}
  }

  Future<void> _loadRefs() async {
    if (orgId == null) return;
    try {
      final prods = await _client
          .from('products')
          .select('id, name, sku, selling_price, cost_price, base_uom_id, uoms:base_uom_id(name, abbreviation)')
          .eq('org_id', orgId!)
          .eq('is_active', true)
          .order('name');
      final custs = await _client
          .from('customers')
          .select('id, shop_name, phone')
          .eq('org_id', orgId!)
          .order('shop_name');
      final brs = await _client
          .from('branches')
          .select('id, name')
          .eq('org_id', orgId!)
          .eq('is_active', true)
          .order('name');
      if (!mounted) return;
      setState(() {
        _products = List<Map<String, dynamic>>.from(prods);
        _customers = List<Map<String, dynamic>>.from(custs);
        _branches = List<Map<String, dynamic>>.from(brs);
      });
    } catch (_) {}
  }

  Future<void> _loadList() async {
    if (orgId == null) return;
    try {
      // No FK from quotations → customers/branches, so we can't use PostgREST
      // embedded joins (they'd throw PGRST200 and the list would silently stay
      // empty). Fetch plain rows and merge names from the already-loaded
      // _customers / _branches reference lists.
      final rows = await _client
          .from('quotations')
          .select('*')
          .eq('org_id', orgId!)
          .order('created_at', ascending: false);
      if (!mounted) return;
      final list = List<Map<String, dynamic>>.from(rows);
      for (final r in list) {
        final cid = r['customer_id'] as String?;
        final bid = r['branch_id'] as String?;
        final oneOffName = (r['customer_name_text'] as String?)?.trim();
        r['_customer_name'] = cid != null
            ? (_customers.firstWhere((c) => c['id'] == cid, orElse: () => {})['shop_name'] as String?)
            : ((oneOffName != null && oneOffName.isNotEmpty) ? oneOffName : null);
        r['_one_off'] = cid == null && oneOffName != null && oneOffName.isNotEmpty;
        r['_branch_name'] = bid == null ? null
            : (_branches.firstWhere((b) => b['id'] == bid, orElse: () => {})['name'] as String?);
      }

      // Derive the list "Value" from the source of truth. The quotations header
      // has no maintained `total` column, so reading r['total'] renders 0.00 for
      // every row. Instead sum each quotation's persisted quotation_items.line_total
      // (already net of per-line discounts) and reduce by the header global
      // discount — mirroring _grandTotal. One extra query, N+1-free, and it
      // self-heals historical rows with no SQL backfill.
      final qids = list.map((r) => r['id'] as String).toList();
      final Map<String, double> subtotals = {};
      final Map<String, double> gstRaw = {}; // GST on line totals, before the global-discount share
      if (qids.isNotEmpty) {
        // The ids go in the web address; with a few hundred quotations the
        // address got too long for the relay (HTTP 414) and the whole list
        // silently came back empty. Ask in small batches instead.
        final batches = <List<String>>[
          for (var i = 0; i < qids.length; i += 60)
            qids.sublist(i, i + 60 > qids.length ? qids.length : i + 60),
        ];
        final parts = await Future.wait(batches.map((b) => _client
            .from('quotation_items')
            .select('quotation_id, line_total, gst_pct')
            .inFilter('quotation_id', b)));
        final items = <dynamic>[for (final part in parts) ...(part as List)];
        for (final it in items) {
          final qid = it['quotation_id'] as String?;
          if (qid == null) continue;
          final lt = (it['line_total'] as num?)?.toDouble() ?? 0;
          subtotals[qid] = (subtotals[qid] ?? 0) + lt;
          final gp = (it['gst_pct'] as num?)?.toDouble() ?? 0;
          if (gp > 0) gstRaw[qid] = (gstRaw[qid] ?? 0) + lt * gp.clamp(0, 100) / 100;
        }
      }
      for (final r in list) {
        final sub = subtotals[r['id']] ?? 0;
        final gd = (r['global_discount'] as num?)?.toDouble() ?? 0;
        final gdt = r['global_discount_type'] as String? ?? 'fixed';
        final gdAmt = gdt == 'percent' ? sub * gd.clamp(0, 100) / 100 : gd.clamp(0, sub);
        final gst = sub > 0 ? (gstRaw[r['id']] ?? 0) * (1 - gdAmt / sub) : 0.0;
        r['_value'] = sub - gdAmt + gst;
      }

      setState(() => _list = list);
    } catch (_) {}
  }

  // ── Line math ──────────────────────────────────────────────────────────────
  double _lineTotal(Map<String, dynamic> l) {
    final qty = (l['quantity'] as num?)?.toDouble() ?? 0;
    final price = (l['unit_price'] as num?)?.toDouble() ?? 0;
    final d = (l['discount'] as num?)?.toDouble() ?? 0;
    final dt = l['discount_type'] as String? ?? 'fixed';
    final gross = qty * price;
    final da = dt == 'percent' ? gross * d.clamp(0, 100) / 100 : d.clamp(0, gross);
    return gross - da;
  }

  // Sum of line totals (after per-line discounts) — this is the subtotal.
  double get _linesSubtotal => _lines.fold(0.0, (s, l) => s + _lineTotal(l));

  // Global discount amount, applied to the subtotal AFTER line discounts.
  double get _globalDiscAmt {
    final raw = double.tryParse(_globalDiscCtrl.text.trim()) ?? 0;
    if (_globalDiscType == 'percent') {
      return _linesSubtotal * raw.clamp(0, 100) / 100;
    }
    return raw.clamp(0, _linesSubtotal);
  }

  // GST per line = GST % of the line total after its own discount and its share of the global discount.
  double _gstAmt(Map<String, dynamic> l) {
    final pct = ((l['gst_pct'] as num?)?.toDouble() ?? 0).clamp(0, 100);
    if (pct <= 0) return 0;
    final sub = _linesSubtotal;
    final keep = sub > 0 ? 1 - _globalDiscAmt / sub : 1.0;
    return _lineTotal(l) * keep * pct / 100;
  }

  double get _gstTotal => _lines.fold(0.0, (s, l) => s + _gstAmt(l));
  bool get _hasGst => _lines.any((l) => ((l['gst_pct'] as num?) ?? 0) > 0);

  // What the customer pays: lines after discounts, plus GST.
  double get _grandTotal => _linesSubtotal - _globalDiscAmt + _gstTotal;

  // Total WITHOUT GST. This is what goes to the Sales Order, which has no GST column.
  double get _docTotal => _linesSubtotal - _globalDiscAmt;

  // ── New / open / edit ────────────────────────────────────────────────────
  void _newDoc() {
    setState(() {
      _doc = {
        'customer_id': null,
        'customer_name_text': null,
        'customer_phone_text': null,
        'customer_address_text': null,
        'branch_id': branchId,
        'voucher_date': DateTime.now(),
        'valid_until': null,
        'status': 'saved',
        'brand_id': null,
      };
      _clearAllLineCtl();
      _lines = [];
      _notesCtrl.clear();
      _globalDiscCtrl.text = '0';
      _globalDiscType = 'fixed';
    });
    _openedTotal = null;
    _openedSnap = null;
  }

  Future<void> _openDoc(Map<String, dynamic> row) async {
    try {
      final items = await _client
          .from('quotation_items')
          .select('*')
          .eq('quotation_id', row['id'] as String)
          .order('sr_no')
          .order('id');
      // Lines come back exactly as they were entered: by line number, and for
      // any two with the same number, by the order they were saved in.
      int lineNo(Map r) => (r['sr_no'] as num?)?.toInt() ?? 1 << 30;
      int savedSeq(Map r) => int.tryParse('${r['id']}'.split('_').last) ?? 0;
      final sortedItems = List<Map<String, dynamic>>.from(items)
        ..sort((a, b) {
          final c = lineNo(a).compareTo(lineNo(b));
          return c != 0 ? c : savedSeq(a).compareTo(savedSeq(b));
        });
      if (!mounted) return;
      _clearAllLineCtl();
      setState(() {
        _doc = {
          'id': row['id'],
          'customer_id': row['customer_id'],
          'customer_name_text': row['customer_name_text'],
          'customer_phone_text': row['customer_phone_text'],
          'customer_address_text': row['customer_address_text'],
          '_had_addr': row['customer_address_text'] != null,
          'branch_id': row['branch_id'],
          'voucher_number': row['voucher_number'],
          'voucher_date': row['voucher_date'] != null ? DateTime.parse(row['voucher_date'] as String) : DateTime.now(),
          'valid_until': row['valid_until'] != null ? DateTime.parse(row['valid_until'] as String) : null,
          'status': row['status'] ?? 'draft',
          'created_by': row['created_by'],
          'brand_id': row['brand_id'],
          '_saved_brand': row['brand_id'],
        };
        _lines = sortedItems.map((it) => {
              'product_id': it['product_id'],
              'item_name': it['item_name'],
              'uom_id': it['uom_id'],
              'quantity': (it['quantity'] as num?)?.toDouble() ?? 1,
              'unit_price': (it['unit_price'] as num?)?.toDouble() ?? 0,
              'discount': (it['discount'] as num?)?.toDouble() ?? 0,
              'discount_type': it['discount_type'] ?? 'fixed',
              'gst_pct': (it['gst_pct'] as num?)?.toDouble() ?? 0,
            }).toList();
        _notesCtrl.text = row['notes'] as String? ?? '';
        _globalDiscCtrl.text = ((row['global_discount'] as num?)?.toDouble() ?? 0).toString();
        _globalDiscType = row['global_discount_type'] as String? ?? 'fixed';
      });
      _openedTotal = _grandTotal;
      _openedSnap = _snapshot();
    } catch (_) {}
  }

  // ── Lifecycle ───────────────────────────────────────────────────────────
  double? _openedTotal; // total when the quotation was opened (for "edited" notes)
  Map<String, dynamic>? _openedSnap; // header + lines as last saved

  String _q(num? v) {
    final d = (v ?? 0).toDouble();
    return d == d.roundToDouble() ? d.toInt().toString() : d.toStringAsFixed(2);
  }

  Map<String, dynamic> _snapshot() => {
        'customer': _custDisplay(_doc!),
        'branch': _branches.firstWhere((b) => b['id'] == _doc!['branch_id'], orElse: () => const {})['name'],
        'date': _doc!['voucher_date'] is DateTime ? DateFormat('dd MMM yyyy').format(_doc!['voucher_date'] as DateTime) : null,
        'valid': _doc!['valid_until'] is DateTime ? DateFormat('dd MMM yyyy').format(_doc!['valid_until'] as DateTime) : null,
        'brand': _brands.firstWhere((b) => b['id'] == _doc!['brand_id'], orElse: () => const {})['name'] ?? 'Standard format',
        'remarks': _notesCtrl.text.trim(),
        'gdisc': '${_globalDiscCtrl.text.trim()} ${_globalDiscType == 'percent' ? '%' : 'Rs'}',
        'lines': [
          for (final l in _lines)
            {
              'key': l['product_id'] ?? l['item_name'],
              'name': l['item_name'] ?? '-',
              'qty': (l['quantity'] as num?)?.toDouble() ?? 0,
              'rate': (l['unit_price'] as num?)?.toDouble() ?? 0,
              'disc': (l['discount'] as num?)?.toDouble() ?? 0,
              'dtype': l['discount_type'] ?? 'fixed',
              'gst': (l['gst_pct'] as num?)?.toDouble() ?? 0,
            },
        ],
      };

  String _discText(Map l) => (l['disc'] as num) == 0
      ? ''
      : ', discount ${_q(l['disc'] as num)}${l['dtype'] == 'percent' ? '%' : ' Rs'}';

  String _lineText(Map l) => '${l['name']} — ${_q(l['qty'] as num)} × Rs ${money(l['rate'] as num)}${_discText(l)}';

  /// Plain-words list of what changed between two snapshots.
  List<String> _diff(Map<String, dynamic>? a, Map<String, dynamic> b) {
    if (a == null) return ['Saved'];
    final out = <String>[];
    const labels = {
      'customer': 'Customer', 'branch': 'Branch', 'date': 'Date', 'valid': 'Valid until',
      'brand': 'Brand', 'remarks': 'Remarks', 'gdisc': 'Global discount',
    };
    labels.forEach((k, label) {
      final x = '${a[k] ?? ''}'.trim(), y = '${b[k] ?? ''}'.trim();
      if (x != y) out.add('$label: ${x.isEmpty ? '—' : x} → ${y.isEmpty ? '—' : y}');
    });
    final oldLines = List<Map>.from(a['lines'] as List);
    final newLines = List<Map>.from(b['lines'] as List);
    final unmatched = [...oldLines];
    for (final n in newLines) {
      final i = unmatched.indexWhere((o) => o['key'] == n['key']);
      if (i < 0) {
        out.add('+ Added ${_lineText(n)}');
        continue;
      }
      final o = unmatched.removeAt(i);
      final parts = <String>[];
      if (o['qty'] != n['qty']) parts.add('qty ${_q(o['qty'] as num)} → ${_q(n['qty'] as num)}');
      if (o['rate'] != n['rate']) parts.add('rate Rs ${money(o['rate'] as num)} → Rs ${money(n['rate'] as num)}');
      if (o['disc'] != n['disc'] || o['dtype'] != n['dtype']) {
        String dt(Map l) => (l['disc'] as num) == 0 ? 'none' : '${_q(l['disc'] as num)}${l['dtype'] == 'percent' ? '%' : ' Rs'}';
        parts.add('discount ${dt(o)} → ${dt(n)}');
      }
      if ((o['gst'] ?? 0) != (n['gst'] ?? 0)) parts.add('GST ${_q((o['gst'] ?? 0) as num)}% → ${_q((n['gst'] ?? 0) as num)}%');
      if (o['name'] != n['name']) parts.add('name "${o['name']}" → "${n['name']}"');
      if (parts.isNotEmpty) out.add('~ ${n['name']}: ${parts.join(', ')}');
    }
    for (final o in unmatched) {
      out.add('− Removed ${_lineText(o)}');
    }
    return out;
  }
  Future<void> _logEvent(String event, String detail) async {
    final id = _doc?['id'] as String?;
    if (id == null || orgId == null) return;
    final u = ref.read(currentUserProvider);
    try {
      await _client.from('quotation_events').insert({
        'org_id': orgId, 'quotation_id': id, 'voucher_number': _doc!['voucher_number'],
        'event': event, 'detail': detail, 'by_id': u?.id, 'by_name': u?.name,
      });
    } catch (_) {/* lifecycle is best-effort; never blocks the action */}
  }

  Future<void> _showLifecycle() async {
    final id = _doc?['id'] as String?;
    if (id == null) return;
    List<Map<String, dynamic>> rows = [];
    try {
      rows = List<Map<String, dynamic>>.from(await _client.from('quotation_events')
          .select().eq('quotation_id', id).order('at') as List);
    } catch (e) {
      _toast(friendlyError('Could not load the history', e));
      return;
    }
    if (!mounted) return;
    IconData icon(String e) => switch (e) {
          'created' => Icons.add_circle_outline,
          'edited' => Icons.edit_outlined,
          'printed' => Icons.print_outlined,
          'exported' => Icons.ios_share,
          'status' => Icons.flag_outlined,
          'deleted' => Icons.delete_outline,
          _ => Icons.circle_outlined,
        };
    String title(String e) => switch (e) {
          'created' => 'Created',
          'edited' => 'Edited',
          'printed' => 'Printed',
          'exported' => 'Exported',
          'status' => 'Status changed',
          'deleted' => 'Deleted',
          _ => e,
        };
    await showDialog(context: context, builder: (c) => AlertDialog(
      title: Text('Lifecycle · ${_doc!['voucher_number'] ?? ''}'),
      content: SizedBox(
        width: 460,
        child: rows.isEmpty
            ? const Text('No history recorded yet. Steps are recorded from now on.',
                style: TextStyle(color: AppTheme.textSecondary))
            : ListView(shrinkWrap: true, children: [
                for (final r in rows)
                  ListTile(
                    dense: true,
                    leading: Icon(icon('${r['event']}'), color: AppTheme.primary, size: 20),
                    title: Text(title('${r['event']}'), style: const TextStyle(fontWeight: FontWeight.w600)),
                    subtitle: Text([
                      if ('${r['detail'] ?? ''}'.isNotEmpty) '${r['detail']}',
                      [
                        if ('${r['by_name'] ?? ''}'.isNotEmpty) '${r['by_name']}',
                        DateFormat(orgTime('dd MMM yyyy, h:mm a')).format(DateTime.parse('${r['at']}').toLocal()),
                      ].join(' · '),
                    ].join('\n')),
                  ),
              ]),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('Close'))],
    ));
  }

  Future<void> _deleteQuotation() async {
    final id = _doc?['id'] as String?;
    if (id == null) return;
    final no = _doc!['voucher_number'] ?? 'this quotation';
    final exported = _doc!['status'] == 'exported';
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('Delete $no?'),
        content: Text(exported
            ? 'This quotation was already exported. The sales order / POS bill made from it stays; only the quotation is deleted. This cannot be undone.'
            : 'The quotation and its lines will be removed. This cannot be undone.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppTheme.danger),
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await _client.rpc('delete_quotation', params: {'p_id': id});
      _closeDoc();
      await _loadList();
      _toast('$no deleted');
    } catch (e) {
      _toast(friendlyError('Could not delete', e));
    }
  }

  void _closeDoc() => setState(() { _clearAllLineCtl(); _doc = null; _lines = []; _dupLine = null; _dupMsg = null; });

  void _pickProduct(int idx, Map<String, dynamic> p) {
    if (_goToDuplicate(p, exceptIdx: idx)) return;
    setState(() {
      final l = _lines[idx];
      l['product_id'] = p['id'];
      l['item_name'] = p['name'];
      l['uom_id'] = p['base_uom_id'];
      final newPrice = (p['selling_price'] as num?)?.toDouble() ?? 0.0;
      l['unit_price'] = newPrice;
      // keep the price field's controller in sync with the new product
      (_ctl(l)['priceCtrl'] as TextEditingController).text = newPrice.toStringAsFixed(2);
      _applyCustDisc(l, onlyIfEmpty: true);
    });
  }

  // ── Save ─────────────────────────────────────────────────────────────────
  Future<void> _save() async {
    if (_doc == null || orgId == null) return;
    if (_saving) return; // a second click while saving must not save twice
    if (_doc!['branch_id'] == null) { _toast('Select a branch'); return; }
    if (_lines.isEmpty) { _toast('Add at least one line'); return; }
    if (_lines.any((l) => l['product_id'] == null)) { _toast('Every line needs a product'); return; }

    setState(() => _saving = true);
    try {
      final isNew = _doc!['id'] == null;
      String qid = _doc!['id'] as String? ?? 'qt_${DateTime.now().microsecondsSinceEpoch}';
      String? vnum = _doc!['voucher_number']?.toString();

      // Each brand has its own number series (update 432); a quotation moved
      // to another brand gets that brand's next number.
      final brandChanged = !isNew && _doc!['brand_id'] != _doc!['_saved_brand'];
      String? oldNumber;
      if (isNew || brandChanged) {
        try {
          final n = await _client.rpc('next_quotation_number',
              params: {'p_org': orgId, 'p_brand': _doc!['brand_id']});
          if (n is String && n.isNotEmpty) {
            oldNumber = vnum;
            vnum = n;
          }
        } catch (_) {/* older database: fall back below */}
      }
      if (isNew && (vnum == null || vnum.isEmpty)) {
        final y = DateTime.now().year;
        try {
          // next_voucher_number does NOT track the 'QT' sequence — it returned a
          // bare "1" for every quotation, so serials collided. Derive the next
          // number from this org's existing quotations for the year (same
          // approach as CPV/CRV/JV) and format it QT-YEAR-#### like every other
          // voucher.
          final existing = await _client
              .from('quotations')
              .select('voucher_number')
              .eq('org_id', orgId ?? '')
              .like('voucher_number', '${await VoucherPrefix.of(orgId)}QT-$y-%');
          int mx = 0;
          for (final r in (existing as List)) {
            final n = int.tryParse((r['voucher_number'] as String? ?? '').split('-').last) ?? 0;
            if (n > mx) mx = n;
          }
          vnum = '${await VoucherPrefix.of(orgId)}QT-$y-${(mx + 1).toString().padLeft(4, '0')}';
        } catch (_) { vnum = null; }
      }

      final header = {
        'id': qid,
        'org_id': orgId,
        'branch_id': _doc!['branch_id'],
        'customer_id': _doc!['customer_id'],
        // One-off prospect name; null whenever a real customer is linked.
        'customer_name_text': _doc!['customer_id'] == null ? _doc!['customer_name_text'] : null,
        'customer_phone_text': _doc!['customer_id'] == null ? _doc!['customer_phone_text'] : null,
        // Only sent when there is an address (or one was saved before), so a save never depends on the new column otherwise.
        if (_doc!['customer_id'] == null && '${_doc!['customer_address_text'] ?? ''}'.trim().isNotEmpty)
          'customer_address_text': '${_doc!['customer_address_text']}'.trim()
        else if (_doc!['_had_addr'] == true)
          'customer_address_text': null,
        'voucher_number': vnum,
        'voucher_date': DateFormat('yyyy-MM-dd').format(_doc!['voucher_date'] as DateTime),
        'valid_until': _doc!['valid_until'] != null ? DateFormat('yyyy-MM-dd').format(_doc!['valid_until'] as DateTime) : null,
        'status': _doc!['status'] ?? 'saved',
        'notes': _notesCtrl.text.trim().isEmpty ? null : _notesCtrl.text.trim(),
        'global_discount': double.tryParse(_globalDiscCtrl.text.trim()) ?? 0,
        'global_discount_type': _globalDiscType,
        'brand_id': _doc!['brand_id'],
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      };
      if (isNew) {
        header['created_by'] = ref.read(currentUserProvider)?.id;
        await _client.from('quotations').insert(header);
      } else {
        await _client.from('quotations').update(header).eq('id', qid);
      }

      // Lines keep the exact order on screen: line number 1..n, and the id
      // carries the same position (one stamp for the whole save) so the
      // order can never be read back differently.
      final oldIds = isNew
          ? <String>[]
          : [
              for (final r in await _client.from('quotation_items').select('id').eq('quotation_id', qid))
                '${r['id']}'
            ];
      final stamp = DateTime.now().microsecondsSinceEpoch;
      int sr = 1;
      final itemRows = _lines.map((l) => {
            'id': 'qti_${stamp}_${sr.toString().padLeft(4, '0')}',
            'quotation_id': qid,
            'org_id': orgId,
            'sr_no': sr++,
            'product_id': l['product_id'],
            'item_name': l['item_name'],
            'uom_id': l['uom_id'],
            'quantity': (l['quantity'] as num?)?.toDouble() ?? 1,
            'unit_price': (l['unit_price'] as num?)?.toDouble() ?? 0,
            'discount': (l['discount'] as num?)?.toDouble() ?? 0,
            'discount_type': l['discount_type'] ?? 'fixed',
            'line_total': _lineTotal(l),
            if (((l['gst_pct'] as num?) ?? 0) > 0) 'gst_pct': (l['gst_pct'] as num).toDouble(),
          }).toList();
      try {
        await _client.from('quotation_items').insert(itemRows);
      } on PostgrestException catch (e) {
        // If the database allows each line number only once per quotation,
        // clear the old lines first and then add the new ones.
        if (e.code != '23505' || oldIds.isEmpty) rethrow;
        await _client.from('quotation_items').delete().inFilter('id', oldIds);
        oldIds.clear();
        await _client.from('quotation_items').insert(itemRows);
      }
      // Remove the previous copy only after the new one is in, so a failed
      // save never leaves the quotation empty or half-written.
      if (oldIds.isNotEmpty) {
        await _client.from('quotation_items').delete().inFilter('id', oldIds);
      }

      _doc!['id'] = qid;
      _doc!['voucher_number'] = vnum;
      _doc!['_saved_brand'] = _doc!['brand_id'];
      if (brandChanged && oldNumber != null && oldNumber != vnum) {
        final bn = _brands.firstWhere((b) => b['id'] == _doc!['brand_id'], orElse: () => const {})['name'];
        await _logEvent('edited', 'Moved to ${bn ?? 'standard format'} — number changed from $oldNumber to $vnum');
      }
      final totalNow = _grandTotal;
      final snapNow = _snapshot();
      if (isNew) {
        await _logEvent('created', [
          for (final l in snapNow['lines'] as List) '+ ${_lineText(l as Map)}',
          'Total Rs ${money(totalNow)}',
        ].join('\n'));
      } else {
        final changes = _diff(_openedSnap, snapNow);
        if (changes.isNotEmpty) {
          if (_openedTotal != null && (_openedTotal! - totalNow).abs() > 0.004) {
            changes.add('Total Rs ${money(_openedTotal)} → Rs ${money(totalNow)}');
          }
          await _logEvent('edited', changes.join('\n'));
        }
      }
      _openedTotal = totalNow;
      _openedSnap = snapNow;
      if (!mounted) return;
      _toast('Quotation ${vnum ?? ''} saved');
      await _loadList();
      setState(() => _saving = false);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      _toast('Save failed: $e');
    }
  }

  // ── Export ─────────────────────────────────────────────────────────────────
  Future<void> _exportDialog() async {
    if (_doc == null) return;
    if (_doc!['id'] == null) { _toast('Save the quotation first'); return; }
    final choice = await showDialog<String>(
      context: context,
      builder: (dctx) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Padding(padding: const EdgeInsets.fromLTRB(20, 18, 20, 4), child: Row(children: [
              const Icon(Icons.ios_share, size: 20, color: AppTheme.primary),
              const SizedBox(width: 8),
              const Text('Export Quotation', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
              const Spacer(),
              IconButton(icon: const Icon(Icons.close, size: 20), onPressed: () => Navigator.pop(dctx)),
            ])),
            const SizedBox(height: 4),
            ListTile(
              leading: const Icon(Icons.description_outlined, color: AppTheme.primary),
              title: const Text('Sales Order (Draft)', style: TextStyle(fontWeight: FontWeight.w600)),
              subtitle: const Text('Create a draft SO with these lines'),
              onTap: () => Navigator.pop(dctx, 'so'),
            ),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.point_of_sale, color: AppTheme.primary),
              title: const Text('POS Drawer', style: TextStyle(fontWeight: FontWeight.w600)),
              subtitle: const Text("Send to the branch's open POS session as a held bill"),
              onTap: () => Navigator.pop(dctx, 'pos'),
            ),
            const SizedBox(height: 12),
          ]),
        ),
      ),
    );
    if (choice == 'so') await _exportToSO();
    if (choice == 'pos') await _exportToPOS();
  }

  Future<void> _markExported([String detail = '']) async {
    final id = _doc?['id'] as String?;
    if (id == null) return;
    await _logEvent('exported', detail);
    try {
      await _client.from('quotations').update({'status': 'exported', 'updated_at': DateTime.now().toUtc().toIso8601String()}).eq('id', id);
      _doc!['status'] = 'exported';
      await _loadList();
    } catch (_) {}
  }

  Future<void> _setStatus(String status) async {
    final id = _doc?['id'] as String?;
    if (id == null) { _toast('Save the quotation first'); return; }
    try {
      await _client.from('quotations').update({'status': status, 'updated_at': DateTime.now().toUtc().toIso8601String()}).eq('id', id);
      setState(() => _doc!['status'] = status);
      await _logEvent('status', 'Marked as ${status[0].toUpperCase()}${status.substring(1)}');
      await _loadList();
      _toast('Marked as ${status[0].toUpperCase()}${status.substring(1)}');
    } catch (e) { _toast(friendlyError('That did not save', e)); }
  }

  // Display name for a quotation: a registered customer's shop_name, else the
  // free-text one-off name, else Walk-in. Used by the list, header and PDFs.
  String _custDisplay(Map<String, dynamic> d) {
    final cid = d['customer_id'] as String?;
    if (cid != null) {
      return (_customers.firstWhere((c) => c['id'] == cid,
          orElse: () => {'shop_name': '-'})['shop_name'] as String?) ?? '-';
    }
    final txt = (d['customer_name_text'] as String?)?.trim();
    if (txt != null && txt.isNotEmpty) return txt;
    return 'Walk-in / none';
  }

  // True when the quotation carries a typed-in name rather than a real customer.
  bool _isOneOff(Map<String, dynamic> d) =>
      (d['customer_id'] as String?) == null &&
      ((d['customer_name_text'] as String?)?.trim().isNotEmpty ?? false);

  // Searchable customer picker: type to filter by shop name, plus a
  // "Walk-in / none" option to clear the selection, plus a free-text
  // "one-off name" option so a quote can be raised for a prospect without
  // polluting the customer master. A one-off stores customer_name_text /
  // customer_phone_text and leaves customer_id null — no customers row is
  // created. The SO confirm guard forces a real customer before anything
  // can post to AR.
  Future<void> _pickCustomer() async {
    String q = '';
    final picked = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (dctx) => StatefulBuilder(builder: (dctx, setModal) {
        final raw = q.trim();
        final ql = raw.toLowerCase();
        final filtered = _customers.where((c) =>
            matchesQuery('${c['shop_name'] ?? ''} ${c['phone'] ?? ''}', ql)).toList();
        return Dialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520, maxHeight: 560),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Padding(padding: const EdgeInsets.fromLTRB(16, 14, 8, 6), child: Row(children: [
                const Expanded(child: Text('Select Customer', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700))),
                IconButton(icon: const Icon(Icons.close, size: 20), onPressed: () => Navigator.of(dctx).pop()),
              ])),
              Padding(padding: const EdgeInsets.fromLTRB(16, 0, 16, 8), child: TextField(
                autofocus: true,
                decoration: InputDecoration(hintText: 'Search name or phone…', prefixIcon: const Icon(Icons.search, size: 20), isDense: true, border: OutlineInputBorder(borderRadius: BorderRadius.circular(8))),
                onChanged: (v) => setModal(() => q = v),
              )),
              const Divider(height: 1),
              Flexible(child: ListView(children: [
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.person_off_outlined, size: 18, color: AppTheme.textSecondary),
                  title: const Text('Walk-in / none', style: TextStyle(fontSize: 13.5)),
                  onTap: () => Navigator.of(dctx).pop({'id': null, '_oneOff': false}),
                ),
                if (raw.isNotEmpty)
                  ListTile(
                    dense: true,
                    leading: const Icon(Icons.edit_note, size: 18, color: AppTheme.primary),
                    title: Text('Use "$raw" as a one-off name',
                        style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: AppTheme.primary)),
                    subtitle: const Text('No customer record is created',
                        style: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                    onTap: () => Navigator.of(dctx).pop({'id': null, '_oneOff': true, '_name': raw}),
                  ),
                const Divider(height: 1),
                ...filtered.map((c) => ListTile(
                      dense: true,
                      title: Text(c['shop_name'] as String? ?? '-', style: const TextStyle(fontSize: 13.5)),
                      subtitle: (c['phone'] as String?)?.isNotEmpty == true
                          ? Text(c['phone'] as String, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary))
                          : null,
                      onTap: () => Navigator.of(dctx).pop({...c, '_oneOff': false}),
                    )),
              ])),
            ]),
          ),
        );
      }),
    );
    if (picked == null) return;
    final oneOff = picked['_oneOff'] == true;
    if (oneOff) {
      // Optional mobile number and address for the one-off name.
      final phoneCtrl = TextEditingController();
      final addrCtrl = TextEditingController();
      final ok = await showDialog<bool>(
        context: context,
        builder: (c2) => AlertDialog(
          title: Text('One-off: ${picked['_name']}'),
          content: SizedBox(width: 320, child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Align(alignment: Alignment.centerLeft, child: Text(
              'This name is stored on the quotation only. No customer record is created.',
              style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
            const SizedBox(height: 12),
            TextField(controller: phoneCtrl, decoration: const InputDecoration(labelText: 'Mobile number (optional)'), autofocus: true, textInputAction: TextInputAction.next),
            const SizedBox(height: 8),
            TextField(
              controller: addrCtrl,
              decoration: const InputDecoration(labelText: 'Address (optional)'),
              minLines: 1,
              maxLines: 3,
              keyboardType: TextInputType.multiline,
            ),
          ])),
          actions: [
            TextButton(onPressed: () => Navigator.of(c2).pop(false), child: const Text('Cancel')),
            ElevatedButton(onPressed: () => Navigator.of(c2).pop(true), child: const Text('Use name')),
          ],
        ),
      );
      final phoneTxt = phoneCtrl.text.trim(), addrTxt = addrCtrl.text.trim();
      phoneCtrl.dispose();
      addrCtrl.dispose();
      if (ok != true) return;
      setState(() {
        _doc!['customer_id'] = null;
        _doc!['customer_name_text'] = picked['_name'] as String?;
        _doc!['customer_phone_text'] = phoneTxt.isEmpty ? null : phoneTxt;
        _doc!['customer_address_text'] = addrTxt.isEmpty ? null : addrTxt;
      });
      _refreshCustDisc(null, apply: true);
      return;
    }
    // Registered customer, or Walk-in/none: clear any one-off name.
    setState(() {
      _doc!['customer_id'] = picked['id'] as String?;
      _doc!['customer_name_text'] = null;
      _doc!['customer_phone_text'] = null;
      _doc!['customer_address_text'] = null;
    });
    _refreshCustDisc(_doc!['customer_id'] as String?, apply: true);
  }

  Future<void> _exportToSO() async {
    if (orgId == null || _doc == null) return;
    // A one-off quotation has no real customer. The SO is created with a null
    // customer_id and the user picks/creates one there — the SO confirm guard
    // ("Select a customer before confirming") blocks it going any further, so
    // nothing can reach DO/SI/AR without a party. Warn up front so the empty
    // customer field on the SO isn't a surprise.
    if (_isOneOff(_doc!)) {
      final go = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('One-off customer name'),
          content: SizedBox(width: 380, child: Text(
            '"${_doc!['customer_name_text']}" is a typed-in name, not a registered customer.\n\n'
            'The Sales Order will be created with no customer selected. You will need to '
            'select or create a customer on the SO before it can be confirmed.',
            style: const TextStyle(fontSize: 13),
          )),
          actions: [
            TextButton(onPressed: () => Navigator.of(c).pop(false), child: const Text('Cancel')),
            ElevatedButton(onPressed: () => Navigator.of(c).pop(true), child: const Text('Continue')),
          ],
        ),
      );
      if (go != true) return;
    }
    setState(() => _saving = true);
    try {
      final y = DateTime.now().year;
      String? soVnum;
      try {
        soVnum = await VoucherPrefix.apply(orgId, await _client.rpc('next_voucher_number', params: {
          'p_org_id': orgId, 'p_branch_id': _doc!['branch_id'], 'p_type': 'SO', 'p_year': y,
        }), type: 'SO', year: y) as String?;
      } catch (_) { soVnum = null; }

      final soId = 'so_${DateTime.now().microsecondsSinceEpoch}';
      await _client.from('sales_orders').insert({
        'id': soId,
        'org_id': orgId,
        'customer_id': _doc!['customer_id'],
        'branch_id': _doc!['branch_id'],
        'status': 'draft',
        'is_locked': false,
        'source': 'quotation',
        'voucher_number': soVnum,
        'voucher_date': DateFormat('yyyy-MM-dd').format(_doc!['voucher_date'] as DateTime),
        'notes': (() {
          final base = 'From quotation ${_doc!['voucher_number'] ?? ''}';
          final gd = double.tryParse(_globalDiscCtrl.text.trim()) ?? 0;
          if (gd <= 0) return base;
          final label = _globalDiscType == 'percent' ? '$gd%' : 'Rs. ${money(gd)}';
          return '$base | Global discount: $label (apply at invoice)';
        })(),
        'created_by': ref.read(currentUserProvider)?.id,
        'ordered_at': DateTime.now().toUtc().toIso8601String(),
      });

      final soItems = _lines.map((l) => {
            'id': 'soi_${DateTime.now().microsecondsSinceEpoch}_${_lines.indexOf(l)}',
            'sales_order_id': soId,
            'product_id': l['product_id'],
            'uom_id': l['uom_id'],
            'quantity': (l['quantity'] as num?)?.toDouble() ?? 1,
            'unit_price': (l['unit_price'] as num?)?.toDouble() ?? 0,
            'discount': (l['discount'] as num?)?.toDouble() ?? 0,
            'qty_delivered': 0,
            'is_foc': false,
          }).toList();
      await _client.from('sales_order_items').insert(soItems);

      await _markExported('To draft Sales Order ${soVnum ?? ''}'.trim());
      if (!mounted) return;
      setState(() => _saving = false);
      _toast('Draft SO ${soVnum ?? ''} created');
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      _toast('SO export failed: $e');
    }
  }

  Future<void> _exportToPOS() async {
    if (orgId == null || _doc == null) return;
    setState(() => _saving = true);
    try {
      // Find an OPEN POS session for this branch.
      final sessions = await _client
          .from('pos_sessions')
          .select('id, branch_id, status')
          .eq('org_id', orgId!)
          .eq('branch_id', _doc!['branch_id'])
          .eq('status', 'open')
          .order('opened_at', ascending: false)
          .limit(1);
      final list = List<Map<String, dynamic>>.from(sessions);
      if (list.isEmpty) {
        if (!mounted) return;
        setState(() => _saving = false);
        final bname = _branches.firstWhere((b) => b['id'] == _doc!['branch_id'], orElse: () => {'name': 'this branch'})['name'];
        _toast('No open POS session for $bname — open one first');
        return;
      }
      final sessionId = list.first['id'] as String;

      // Build the held-bill items jsonb from the quotation lines.
      final items = _lines.map((l) => {
            'product_id': l['product_id'],
            'name': l['item_name'],
            'uom_id': l['uom_id'],
            'quantity': (l['quantity'] as num?)?.toDouble() ?? 1,
            'unit_price': (l['unit_price'] as num?)?.toDouble() ?? 0,
            'discount': (l['discount'] as num?)?.toDouble() ?? 0,
            'discount_type': l['discount_type'] ?? 'fixed',
          }).toList();

      // Carries the one-off typed name through to the POS hold when no real
      // customer is linked. customer_id stays null — POS allows an empty
      // customer for cash sales and already blocks credit without one.
      final custName = _custDisplay(_doc!);

      await _client.from('pos_held_bills').insert({
        'id': 'hb_${DateTime.now().microsecondsSinceEpoch}',
        'org_id': orgId,
        'branch_id': _doc!['branch_id'],
        'session_id': sessionId,
        'customer_id': _doc!['customer_id'],
        'customer_name': custName,
        'items': items,
        'order_discount': double.tryParse(_globalDiscCtrl.text.trim()) ?? 0,
        'order_discount_type': _globalDiscType,
        'payment_method': 'cash',
        'total': _docTotal,
        'held_by': ref.read(currentUserProvider)?.id,
        'held_at': DateTime.now().toUtc().toIso8601String(),
        'status': 'held',
      });

      await _markExported('To POS as a held bill');
      if (!mounted) return;
      setState(() => _saving = false);
      _toast('Sent to POS Holds (${_doc!['voucher_number'] ?? ''})');
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      _toast('POS export failed: $e');
    }
  }

  // ── Print / PDF ──────────────────────────────────────────────────────────
  Future<void> _printQuotation() async {
    if (_doc == null || _doc!['id'] == null) { _toast('Save the quotation first'); return; }
    try {
      final custName = _custDisplay(_doc!);
      final custPhone = _doc!['customer_id'] != null
          ? (_customers.firstWhere((c) => c['id'] == _doc!['customer_id'], orElse: () => {'phone': null})['phone'] as String?)
          : (_doc!['customer_phone_text'] as String?);
      final custAddress = _doc!['customer_id'] == null ? (_doc!['customer_address_text'] as String?) : null;
      final branchName = _branches.firstWhere((b) => b['id'] == _doc!['branch_id'], orElse: () => {'name': null})['name'] as String?;

      double subtotal = 0;
      double discTotal = 0;
      final lines = _lines.map((l) {
        final qty = (l['quantity'] as num?)?.toDouble() ?? 0;
        final price = (l['unit_price'] as num?)?.toDouble() ?? 0;
        final d = (l['discount'] as num?)?.toDouble() ?? 0;
        final dt = l['discount_type'] as String? ?? 'fixed';
        final gross = qty * price;
        final da = dt == 'percent' ? gross * d.clamp(0, 100) / 100 : d.clamp(0, gross);
        final pct = gross > 0 ? (da / gross * 100) : 0.0; // effective % for the PDF column
        subtotal += gross;
        discTotal += da;
        final prod = _products.firstWhere((p) => p['id'] == l['product_id'], orElse: () => {});
        final uomAbbr = prod.isEmpty ? null : ((prod['uoms']?['abbreviation'] as String?) ?? (prod['uoms']?['name'] as String?));
        return VoucherLine(
          product: l['item_name'] as String? ?? '-',
          sku: prod['sku'] as String?,
          uom: uomAbbr,
          qty: qty,
          unitPrice: price,
          discountPct: pct,
          lineTotal: gross - da + _gstAmt(l), // the printed Amount includes the line's GST
          gstPct: ((l['gst_pct'] as num?) ?? 0).toDouble(),
          gstAmt: _gstAmt(l),
        );
      }).toList();

      final realOrg = ref.read(currentUserProvider)?.orgName ?? 'Opstation';
      final realBranch = _branches.firstWhere((b) => b['id'] == _doc!['branch_id'], orElse: () => {'name': null})['name'] as String?;
      final validUntil = _doc!['valid_until'] != null
          ? DateFormat('dd MMM yyyy').format(_doc!['valid_until'] as DateTime)
          : null;
      final globalDisc = _globalDiscAmt;
      final remarksText = _notesCtrl.text.trim();

      // "Prepared By" = the user who created/saved this quotation.
      String? preparedBy;
      final createdBy = _doc!['created_by'] as String?;
      if (createdBy != null) {
        try {
          final u = await _client.from('users').select('name').eq('id', createdBy).maybeSingle();
          preparedBy = u?['name'] as String?;
        } catch (_) {}
      }
      preparedBy ??= ref.read(currentUserProvider)?.name;

      // Validity + Remarks share one row (as relatedRefs cells) to save space.
      final refs = <String, String>{};
      if (validUntil != null) refs['Valid Until'] = validUntil;
      if (remarksText.isNotEmpty) refs['Remarks'] = remarksText;

      final brandRow = _brands.firstWhere((b) => b['id'] == _doc!['brand_id'], orElse: () => const {});
      // A voided quotation always prints in the standard format with its VOID mark.
      if (brandRow.isNotEmpty && VoucherPdf.voidMark(_doc) == null) {
        final design = QuoteDesign(Map<String, dynamic>.from((brandRow['design'] as Map?) ?? const {}));
        final number = (_doc!['voucher_number']?.toString().isNotEmpty ?? false) ? _doc!['voucher_number'].toString() : '(unsaved)';
        final bytes = await buildBrandQuotationPdf(
          design,
          QuoteBrand.fromRow(brandRow),
          QuoteData(
            number: number,
            date: DateFormat('dd MMM yyyy').format(_doc!['voucher_date'] as DateTime),
            validUntil: validUntil,
            customer: custName,
            customerPhone: custPhone,
            customerAddress: (custAddress ?? '').trim().isEmpty ? null : custAddress!.trim(),
            preparedBy: _printPreparedBy ? preparedBy : null,
            remarks: remarksText.isEmpty ? null : remarksText,
            lines: [
              for (final l in lines)
                QuoteLine(item: l.product, sku: l.sku, uom: l.uom, qty: l.qty, price: l.unitPrice ?? 0,
                    discPct: l.discountPct ?? 0, total: l.lineTotal ?? 0, gstPct: l.gstPct ?? 0, gstAmt: l.gstAmt ?? 0),
            ],
            subtotal: subtotal,
            discount: discTotal + globalDisc,
            gst: _hasGst ? _gstTotal : 0,
            grandTotal: subtotal - discTotal - globalDisc + (_hasGst ? _gstTotal : 0),
          ),
        );
        await _logEvent('printed', 'Under brand ${brandRow['name']}');
        await showPdf(bytes, '${brandRow['name']} $number.pdf'.replaceAll(RegExp(r'[^A-Za-z0-9 ._-]'), ''));
        return;
      }
      await _logEvent('printed', 'Standard format');
      await VoucherPdf.printVoucher(
      watermark: VoucherPdf.docMark(_doc),
        voucherNumber: (_doc!['voucher_number']?.toString().isNotEmpty ?? false)
            ? _doc!['voucher_number'].toString()
            : '(unsaved)',
        voucherTypeLabel: 'Quotation',
        orgName: _printCustomCompany && _customCompanyAllowed
            ? _customCompanyName
            : (_printCompany ? realOrg : ''),
        branchName: _printBranch ? realBranch : null,
        date: DateFormat('dd MMM yyyy').format(_doc!['voucher_date'] as DateTime),
        customerOrSupplier: custName,
        customerPhone: custPhone,
        customerAddress: (custAddress ?? '').trim().isEmpty ? null : custAddress!.trim(),
        status: null, // no voucher status on quotation print
        remarks: null, // remarks now rendered in the shared row below
        relatedRefs: refs.isEmpty ? null : refs,
        preparedBy: _printPreparedBy ? preparedBy : null,
        lines: lines,
        subtotal: subtotal,
        discountTotal: discTotal + globalDisc,
        gstTotal: _hasGst ? _gstTotal : null,
        grandTotal: subtotal - discTotal - globalDisc + (_hasGst ? _gstTotal : 0),
        footerNote: null,
      );
    } catch (e) {
      _toast('Print failed: $e');
    }
  }

  void _toast(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating));
  }

  // ── UI ───────────────────────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    _ensureCustDisc();
    if (_loading) return const Center(child: CircularProgressIndicator());
    return _doc == null ? _buildList() : _buildEditor();
  }

  bool _isExpired(Map<String, dynamic> r) {
    final vu = r['valid_until'] as String?;
    if (vu == null || vu.isEmpty) return false;
    final d = DateTime.tryParse(vu);
    if (d == null) return false;
    final today = DateTime.now();
    return d.isBefore(DateTime(today.year, today.month, today.day));
  }

  Widget _buildList() {
    final q = _search.trim().toLowerCase();
    final rows = _list.where((r) {
      final status = r['status'] as String? ?? 'saved';
      final expired = _isExpired(r);
      switch (_statusFilter) {
        case 'all': break;
        case 'expired':
          if (!expired) return false;
          break;
        case 'saved':
        case 'draft':
        case 'exported':
          // An expired quote is shown under Expired, not its stored status.
          if (expired || status != _statusFilter) return false;
          break;
        default:
          if (status != _statusFilter) return false;
      }
      return matchesQuery('${r['voucher_number'] ?? ''} ${r['_customer_name'] ?? ''}', q);
    }).toList();

    return Padding(
      padding: const EdgeInsets.all(20),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Text('Quotations', style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
          const Spacer(),
          if (_isAdmin && orgId != null) ...[
            OutlinedButton.icon(
              onPressed: () async {
                await showBrandManager(context, orgId!);
                final b = await loadQuotationBrands(orgId!);
                if (mounted) setState(() => _brands = b);
              },
              icon: const Icon(Icons.palette_outlined, size: 18),
              label: const Text('Brands'),
            ),
            const SizedBox(width: 10),
          ],
          ElevatedButton.icon(
            onPressed: _newDoc,
            icon: const Icon(Icons.add, size: 18),
            label: const Text('New Quotation'),
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, foregroundColor: Colors.white),
          ),
        ]),
        const SizedBox(height: 4),
        Text('${_list.length} quotations', style: const TextStyle(color: AppTheme.textSecondary)),
        const SizedBox(height: 16),
        Row(children: [
          Expanded(child: TextField(
            decoration: InputDecoration(
              hintText: 'Search by number or customer...',
              prefixIcon: const Icon(Icons.search, size: 18),
              isDense: true, filled: true, fillColor: const Color(0xFFF8F9FA),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
            ),
            onChanged: (v) => setState(() => _search = v),
          )),
          const SizedBox(width: 12),
          DropdownButton<String>(
            value: _statusFilter,
            underline: const SizedBox(),
            items: const [
              DropdownMenuItem(value: 'all', child: Text('All')),
              DropdownMenuItem(value: 'saved', child: Text('Saved')),
              DropdownMenuItem(value: 'draft', child: Text('Draft')),
              DropdownMenuItem(value: 'exported', child: Text('Exported')),
              DropdownMenuItem(value: 'expired', child: Text('Expired')),
            ],
            onChanged: (v) => setState(() => _statusFilter = v ?? 'all'),
          ),
        ]),
        const SizedBox(height: 12),
        Expanded(child: HScrollOnNarrow(minWidth: 910, child: Column(children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: const BoxDecoration(color: Color(0xFFF8F9FA)),
          child: Row(children: const [
            Expanded(flex: 2, child: Text('Number', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
            Expanded(flex: 3, child: Text('Customer', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
            Expanded(flex: 2, child: Text('Branch', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
            Expanded(flex: 2, child: Text('Date', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
            Expanded(flex: 2, child: Padding(padding: EdgeInsets.only(right: 16), child: Text('Value', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary), textAlign: TextAlign.right))),
            Expanded(flex: 2, child: Text('Valid Until', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
            Expanded(flex: 2, child: Text('Status', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
          ]),
        ),
        const Divider(height: 1),
        Expanded(child: rows.isEmpty
          ? const Center(child: BranchEmptyHint('No quotations', style: TextStyle(color: AppTheme.textSecondary)))
          : VoucherSortedList(items: rows, builder: (vsRows) => ListView.separated(
              itemCount: vsRows.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (_, i) {
                final r = vsRows[i];
                final status = _isExpired(r) ? 'expired' : (r['status'] as String? ?? 'saved');
                return InkWell(
                  onTap: () => _openDoc(r),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                    child: Row(children: [
                      Expanded(flex: 2, child: Text(r['voucher_number'] as String? ?? '-', style: const TextStyle(fontWeight: FontWeight.w600, color: AppTheme.primary))),
                      Expanded(flex: 3, child: Row(children: [
                        Flexible(child: Text(r['_customer_name'] as String? ?? 'Walk-in', style: const TextStyle(fontSize: 13), overflow: TextOverflow.ellipsis)),
                        if (r['_one_off'] == true) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(color: Colors.orange.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(4)),
                            child: const Text('one-off', style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: Colors.orange)),
                          ),
                        ],
                      ])),
                      Expanded(flex: 2, child: Text(r['_branch_name'] as String? ?? '-', style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary))),
                      Expanded(flex: 2, child: Text(r['voucher_date'] as String? ?? '-', style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary))),
                      Expanded(flex: 2, child: Padding(padding: const EdgeInsets.only(right: 16), child: Text('Rs. ${money((r['_value'] as num?)?.toDouble() ?? 0)}', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600), textAlign: TextAlign.right))),
                      Expanded(flex: 2, child: Text(r['valid_until'] as String? ?? '-', style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary))),
                      Expanded(flex: 2, child: _statusChip(status)),
                    ]),
                  ),
                );
              },
            ))),
        ])))
      ]),
    );
  }

  Widget _statusChip(String s) {
    Color c;
    switch (s) {
      case 'saved': c = Colors.green; break;
      case 'exported': c = AppTheme.primary; break;
      case 'expired': c = Colors.red; break;
      case 'draft': c = Colors.orange; break;
      default: c = Colors.grey;
    }
    return Align(alignment: Alignment.centerLeft, child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(color: c.withOpacity(0.12), borderRadius: BorderRadius.circular(4)),
      child: Text(s[0].toUpperCase() + s.substring(1), style: TextStyle(fontSize: 11, color: c, fontWeight: FontWeight.w700)),
    ));
  }

  Widget _buildEditor() {
    final isNew = _doc!['id'] == null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          IconButton(icon: const Icon(Icons.arrow_back), onPressed: _closeDoc),
          const SizedBox(width: 4),
          Text(isNew ? 'New Quotation' : (_doc!['voucher_number'] as String? ?? 'Quotation'),
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
          const Spacer(),
          if (!isNew) OutlinedButton.icon(
            onPressed: _saving ? null : _printQuotation,
            icon: const Icon(Icons.print_outlined, size: 18),
            label: const Text('Print'),
          ),
          if (!isNew) PopupMenuButton<String>(
            tooltip: 'Options',
            icon: const Icon(Icons.tune, size: 18),
            itemBuilder: (_) => [
              CheckedPopupMenuItem(value: 'company', checked: _printCompany, child: const Text('Show company name')),
              if (_customCompanyAllowed)
                CheckedPopupMenuItem(value: 'customCompany', checked: _printCustomCompany, child: const Text('Show custom company name')),
              CheckedPopupMenuItem(value: 'branch', checked: _printBranch, child: const Text('Show branch')),
              CheckedPopupMenuItem(value: 'preparedBy', checked: _printPreparedBy, child: const Text('Show prepared by')),
              const PopupMenuDivider(),
              if ((_doc!['status'] as String? ?? 'saved') != 'draft')
                const PopupMenuItem(value: 'mark_draft', child: Text('Mark as Draft')),
              if ((_doc!['status'] as String? ?? 'saved') != 'saved')
                const PopupMenuItem(value: 'mark_saved', child: Text('Mark as Saved')),
              const PopupMenuDivider(),
              const PopupMenuItem(value: 'lifecycle', child: Text('Lifecycle')),
              if (_isAdmin) ...[
                const PopupMenuDivider(),
                const PopupMenuItem(value: 'delete', child: Text('Delete quotation', style: TextStyle(color: AppTheme.danger))),
              ],
            ],
            onSelected: (v) {
              if (v == 'company') {
                setState(() {
                _printCompany = !_printCompany;
                if (_printCompany) _printCustomCompany = false; // mutually exclusive
              });
              }
              if (v == 'customCompany') {
                setState(() {
                _printCustomCompany = !_printCustomCompany;
                if (_printCustomCompany) _printCompany = false; // mutually exclusive
              });
              }
              if (v == 'branch') setState(() => _printBranch = !_printBranch);
              if (v == 'preparedBy') setState(() => _printPreparedBy = !_printPreparedBy);
              if (v == 'mark_draft') _setStatus('draft');
              if (v == 'mark_saved') _setStatus('saved');
              if (v == 'delete') _deleteQuotation();
              if (v == 'lifecycle') _showLifecycle();
            },
          ),
          if (!isNew) const SizedBox(width: 10),
          if (!isNew) OutlinedButton.icon(
            onPressed: _saving ? null : _exportDialog,
            icon: const Icon(Icons.ios_share, size: 18),
            label: const Text('Export'),
          ),
          const SizedBox(width: 10),
          ElevatedButton.icon(
            onPressed: _saving ? null : _save,
            icon: _saving
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                : const Icon(Icons.save, size: 18),
            label: const Text('Save'),
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, foregroundColor: Colors.white),
          ),
        ]),
        const SizedBox(height: 10),
        // Header fields — labels inside the boxes, so the whole band is one row tall.
        Wrap(spacing: 10, runSpacing: 8, children: [
          _field('Customer', SizedBox(width: 250, child: InkWell(
            onTap: _pickCustomer,
            child: InputDecorator(
              decoration: _decLabel('Customer'),
              child: Row(children: [
                Expanded(child: Text(
                  _custDisplay(_doc!),
                  maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    color: (_doc!['customer_id'] == null && !_isOneOff(_doc!))
                        ? AppTheme.textSecondary : Colors.black87,
                  ),
                )),
                if (_isOneOff(_doc!))
                  Container(
                    margin: const EdgeInsets.only(right: 4),
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                    decoration: BoxDecoration(color: Colors.orange.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(4)),
                    child: const Text('one-off', style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: Colors.orange)),
                  ),
                const Icon(Icons.arrow_drop_down, size: 20, color: AppTheme.textSecondary),
              ]),
            ),
          ))),
          _field('Branch', SizedBox(width: 200, child: DropdownButtonFormField<String>(
            value: _doc!['branch_id'] as String?,
            isExpanded: true,
            decoration: _decLabel('Branch'),
            items: _branches.map((b) => DropdownMenuItem<String>(value: b['id'] as String, child: Text(b['name'] as String? ?? '-', overflow: TextOverflow.ellipsis))).toList(),
            onChanged: (v) => setState(() => _doc!['branch_id'] = v),
          ))),
          _field('Date', SizedBox(width: 160, child: InkWell(
            onTap: () async {
              final d = await showDatePicker(context: context, initialDate: _doc!['voucher_date'] as DateTime, firstDate: DateTime(2020), lastDate: DateTime(2100));
              if (d != null) setState(() => _doc!['voucher_date'] = d);
            },
            child: InputDecorator(decoration: _decLabel('Date'), child: Text(DateFormat('dd MMM yyyy').format(_doc!['voucher_date'] as DateTime), style: const TextStyle(fontSize: 13))),
          ))),
          _field('Valid Until', SizedBox(width: 170, child: InkWell(
            onTap: () async {
              final d = await showDatePicker(context: context, initialDate: (_doc!['valid_until'] as DateTime?) ?? DateTime.now().add(const Duration(days: 15)), firstDate: DateTime(2020), lastDate: DateTime(2100));
              if (d != null) setState(() => _doc!['valid_until'] = d);
            },
            child: InputDecorator(decoration: _decLabel('Valid Until'), child: Row(children: [
              Expanded(child: Text(_doc!['valid_until'] != null ? DateFormat('dd MMM yyyy').format(_doc!['valid_until'] as DateTime) : '—', style: const TextStyle(fontSize: 13))),
              if (_doc!['valid_until'] != null) InkWell(onTap: () => setState(() => _doc!['valid_until'] = null), child: const Icon(Icons.clear, size: 14)),
            ])),
          ))),
          if (_brands.isNotEmpty || _doc!['brand_id'] != null)
            _field('Brand', SizedBox(width: 220, child: DropdownButtonFormField<String?>(
              value: _brands.any((b) => b['id'] == _doc!['brand_id']) ? _doc!['brand_id'] as String? : null,
              isExpanded: true,
              decoration: _decLabel('Issue under brand'),
              items: [
                const DropdownMenuItem<String?>(value: null, child: Text('Standard format', style: TextStyle(fontSize: 13))),
                for (final b in _brands)
                  DropdownMenuItem<String?>(value: b['id'] as String, child: Text('${b['name']}', overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13))),
              ],
              onChanged: (v) => setState(() => _doc!['brand_id'] = v),
            ))),
        ]),
        const SizedBox(height: 10),
        // Lines header
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: const BoxDecoration(color: Color(0xFFF8F9FA)),
          child: Row(children: const [
            SizedBox(width: 40, child: Text('Sr#', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12, color: AppTheme.textSecondary))),
            Expanded(flex: 4, child: Text('Item', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12, color: AppTheme.textSecondary))),
            Expanded(flex: 1, child: Text('UoM', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12, color: AppTheme.textSecondary))),
            Expanded(flex: 2, child: Text('Qty', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12, color: AppTheme.textSecondary))),
            Expanded(flex: 2, child: Text('Rate', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12, color: AppTheme.textSecondary))),
            Expanded(flex: 2, child: Text('Discount', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12, color: AppTheme.textSecondary))),
            Expanded(flex: 1, child: Text('GST %', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12, color: AppTheme.textSecondary))),
            Expanded(flex: 2, child: Text('GST Amount', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12, color: AppTheme.textSecondary))),
            Expanded(flex: 2, child: Text('Total', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12, color: AppTheme.textSecondary))),
            SizedBox(width: 40),
          ]),
        ),
        const Divider(height: 1),
        Expanded(child: ListView.separated(
          controller: _linesScroll,
          itemCount: _lines.length,
          separatorBuilder: (_, __) => const Divider(height: 1),
          itemBuilder: (_, i) => _lineRow(i),
        )),
        _dupBanner(),
        const Divider(height: 1),
        Padding(padding: const EdgeInsets.symmetric(vertical: 2), child: Row(children: [
          TextButton.icon(
            onPressed: _addLineAndPick,
            icon: const Icon(Icons.add, size: 17),
            label: const Text('Add Line', style: TextStyle(fontSize: 13)),
            style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
          ),
          const SizedBox(width: 6),
          if (_lines.isNotEmpty)
            TextButton.icon(
              onPressed: _bulkDiscountDialog,
              icon: const Icon(Icons.percent, size: 15),
              label: const Text('Discount All Lines', style: TextStyle(fontSize: 13)),
              style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
            ),
          if (_lines.isNotEmpty)
            TextButton.icon(
              onPressed: _bulkGstDialog,
              icon: const Icon(Icons.receipt_long_outlined, size: 15),
              label: const Text('GST All Lines', style: TextStyle(fontSize: 13)),
              style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
            ),
          const Spacer(),
          Text('${_lines.length} line${_lines.length == 1 ? '' : 's'}',
              style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
        ])),
        const SizedBox(height: 6),
        // Totals as a single footer strip. Stacked (Subtotal / Discount / Grand
        // Total on their own rows) plus a separate Remarks box below cost ~170px
        // of height — on a 768px laptop that is three lines of the quotation you
        // cannot see. One row costs ~48px, and Remarks sits beside it.
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: const Color(0xFFF8F9FA),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: AppTheme.border),
          ),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(width: 260, child: TextField(
              controller: _notesCtrl,
              decoration: _decLabel('Remarks (optional)'),
              style: const TextStyle(fontSize: 13),
              // Allow Enter to add new lines (multi-line remarks).
              keyboardType: TextInputType.multiline,
              minLines: 1,
              maxLines: 4,
            )),
            const SizedBox(width: 18),
            Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Subtotal', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
              Text('Rs. ${money(_linesSubtotal)}',
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
            ]),
            const SizedBox(width: 18),
            Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Global Discount', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
              const SizedBox(height: 2),
              Row(mainAxisSize: MainAxisSize.min, children: [
                SizedBox(width: 78, height: 30, child: TextField(
                  controller: _globalDiscCtrl,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  textAlign: TextAlign.right,
                  decoration: _dec(),
                  style: const TextStyle(fontSize: 13),
                  onChanged: (_) => setState(() {}),
                )),
                const SizedBox(width: 4),
                DropdownButton<String>(
                  value: _globalDiscType,
                  underline: const SizedBox(),
                  isDense: true,
                  items: const [
                    DropdownMenuItem(value: 'fixed', child: Text('Rs', style: TextStyle(fontSize: 12))),
                    DropdownMenuItem(value: 'percent', child: Text('%', style: TextStyle(fontSize: 12))),
                  ],
                  onChanged: (v) => setState(() => _globalDiscType = v ?? 'fixed'),
                ),
                const SizedBox(width: 6),
                Text('- ${money(_globalDiscAmt)}',
                    style: const TextStyle(fontSize: 12, color: Colors.orange)),
              ]),
            ]),
            const SizedBox(width: 18),
            Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('GST', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
              Text(_hasGst ? '+ Rs. ${money(_gstTotal)}' : '-',
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
            ]),
            const Spacer(),
            Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: [
              const Text('Grand Total', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
              Text('Rs. ${money(_grandTotal)}',
                  style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w800, color: AppTheme.primary)),
            ]),
          ]),
        ),
      ]),
    );
  }

  Widget _lineRow(int i) {
    final l = _lines[i];
    final c = _ctl(l);
    final prod = _products.firstWhere((p) => p['id'] == l['product_id'], orElse: () => {});
    final uomAbbr = prod.isEmpty ? '-' : ((prod['uoms']?['abbreviation'] as String?) ?? (prod['uoms']?['name'] as String?) ?? '-');
    final flagged = identical(_dupLine, l);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 250),
      color: flagged ? const Color(0xFFFFF1D6) : Colors.transparent,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Row(children: [
        SizedBox(width: 34, child: Text('${i + 1}', style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary))),
        Expanded(flex: 4, child: InkWell(
          onTap: () => _productPicker(i),
          child: InputDecorator(
            decoration: _dec(),
            child: Text(l['item_name'] as String? ?? '+ Select product',
                maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, color: l['item_name'] == null ? AppTheme.textSecondary : Colors.black87)),
          ),
        )),
        Expanded(flex: 1, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 6), child: Text(uomAbbr, style: const TextStyle(fontSize: 13)))),
        Expanded(flex: 2, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 6), child: TextField(
          controller: c['qtyCtrl'] as TextEditingController,
          focusNode: c['qtyFocus'] as FocusNode,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          textInputAction: TextInputAction.next,
          decoration: _dec(),
          style: const TextStyle(fontSize: 13),
          onChanged: (v) => setState(() => l['quantity'] = double.tryParse(v) ?? 0),
          onSubmitted: (_) {
            final f = c['priceFocus'] as FocusNode;
            final pc = c['priceCtrl'] as TextEditingController;
            pc.selection = TextSelection(baseOffset: 0, extentOffset: pc.text.length);
            f.requestFocus();
          },
        ))),
        Expanded(flex: 2, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 6), child: TextField(
          controller: c['priceCtrl'] as TextEditingController,
          focusNode: c['priceFocus'] as FocusNode,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          textInputAction: TextInputAction.next,
          decoration: _dec(),
          style: const TextStyle(fontSize: 13),
          onChanged: (v) => setState(() => l['unit_price'] = double.tryParse(v) ?? 0),
          onSubmitted: (_) {
            final f = c['discFocus'] as FocusNode;
            final dc = c['discCtrl'] as TextEditingController;
            dc.selection = TextSelection(baseOffset: 0, extentOffset: dc.text.length);
            f.requestFocus();
          },
        ))),
        Expanded(flex: 2, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 6), child: Row(children: [
          Expanded(child: TextField(
            controller: c['discCtrl'] as TextEditingController,
            focusNode: c['discFocus'] as FocusNode,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            textInputAction: TextInputAction.done,
            decoration: _dec(),
            style: const TextStyle(fontSize: 13),
            onChanged: (v) => setState(() => l['discount'] = double.tryParse(v) ?? 0),
            onSubmitted: (_) => _addLineAndPick(), // reopen picker for next line
          )),
          const SizedBox(width: 4),
          DropdownButton<String>(
            value: l['discount_type'] as String? ?? 'fixed',
            underline: const SizedBox(),
            isDense: true,
            items: const [DropdownMenuItem(value: 'fixed', child: Text('Rs', style: TextStyle(fontSize: 12))), DropdownMenuItem(value: 'percent', child: Text('%', style: TextStyle(fontSize: 12)))],
            onChanged: (v) => setState(() => l['discount_type'] = v),
          ),
        ]))),
        Expanded(flex: 1, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 6), child: TextField(
          controller: c['gstCtrl'] as TextEditingController,
          focusNode: c['gstFocus'] as FocusNode,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          textInputAction: TextInputAction.done,
          decoration: _dec().copyWith(hintText: '0'),
          style: const TextStyle(fontSize: 13),
          onChanged: (v) => setState(() => l['gst_pct'] = (double.tryParse(v) ?? 0).clamp(0, 100)),
          onSubmitted: (_) => _addLineAndPick(),
        ))),
        Expanded(flex: 2, child: Text(_gstAmt(l) > 0 ? 'Rs. ${money(_gstAmt(l))}' : '-',
            style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary))),
        Expanded(flex: 2, child: Text('Rs. ${money(_lineTotal(l) + _gstAmt(l))}', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600))),
        SizedBox(width: 40, child: IconButton(
          icon: const Icon(Icons.close, size: 16, color: Colors.redAccent),
          visualDensity: VisualDensity.compact,
          onPressed: () => setState(() {
            if (identical(_dupLine, l)) { _dupLine = null; _dupMsg = null; }
            _disposeLineCtl(l);
            _lines.removeAt(i);
          }),
        )),
      ]),
    );
  }

  /// If [p] is already on the quotation (other than line [exceptIdx]), don't add
  /// it again: scroll to that line, highlight it, focus its Qty and show a
  /// banner below the lines. Returns true when a duplicate was found.
  bool _goToDuplicate(Map<String, dynamic> p, {int? exceptIdx}) {
    final pid = p['id'];
    if (pid == null) return false;
    final idx = _lines.indexWhere((l) => l['product_id'] == pid);
    if (idx < 0 || idx == exceptIdx) return false;
    final line = _lines[idx];
    _dupTimer?.cancel();
    setState(() {
      _dupLine = line;
      _dupMsg = '${p['name'] ?? 'This product'} is already on line ${idx + 1}. '
          'Taken you there — update its quantity instead of adding it again.';
    });
    _dupTimer = Timer(const Duration(seconds: 6), () {
      if (mounted) setState(() { _dupLine = null; _dupMsg = null; });
    });
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      if (_linesScroll.hasClients) {
        final pos = _linesScroll.position;
        // Centre the row in the visible list.
        final target = (idx * _lineRowH - pos.viewportDimension / 2 + _lineRowH / 2)
            .clamp(0.0, pos.maxScrollExtent).toDouble();
        await _linesScroll.animateTo(target, duration: const Duration(milliseconds: 280), curve: Curves.easeOutCubic);
      }
      if (!mounted) return;
      final c = _ctl(line);
      final qc = c['qtyCtrl'] as TextEditingController;
      qc.selection = TextSelection(baseOffset: 0, extentOffset: qc.text.length);
      (c['qtyFocus'] as FocusNode).requestFocus();
    });
    return true;
  }

  Widget _dupBanner() => AnimatedSize(
        duration: const Duration(milliseconds: 180),
        child: _dupMsg == null
            ? const SizedBox(width: double.infinity)
            : Container(
                width: double.infinity,
                margin: const EdgeInsets.fromLTRB(8, 6, 8, 0),
                padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFF7E6),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: const Color(0xFFF5C26B)),
                ),
                child: Row(children: [
                  const Icon(Icons.info_outline, size: 18, color: Color(0xFFB45309)),
                  const SizedBox(width: 8),
                  Expanded(child: Text(_dupMsg!, style: const TextStyle(fontSize: 12.5, color: Color(0xFF7C4A03), fontWeight: FontWeight.w600))),
                  IconButton(
                    tooltip: 'Dismiss',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.close, size: 16, color: Color(0xFFB45309)),
                    onPressed: () { _dupTimer?.cancel(); setState(() { _dupLine = null; _dupMsg = null; }); },
                  ),
                ]),
              ),
      );

  // Open the shared product picker (keyboard nav) for an existing line row.
  Future<void> _productPicker(int idx) async {
    final picked = await pickProduct(context, _products, title: 'Select product');
    if (picked != null && picked.isNotEmpty) _pickProduct(idx, picked);
  }

  // Add-product loop with per-line Enter chain:
  //   pick product → line added → focus its Qty → Enter → Price → Enter →
  //   Discount → Enter → reopen picker → repeat. Ends when the picker is
  //   dismissed (× or Esc).
  Future<void> _addLineAndPick() async {
    final picked = await pickProduct(context, _products, title: 'Add product to quotation');
    if (picked == null || picked.isEmpty) return; // × / Esc ends the loop
    if (_goToDuplicate(picked)) return; // already on the quotation → go to that line
    final line = {
      'product_id': picked['id'],
      'item_name': picked['name'],
      'uom_id': picked['base_uom_id'],
      'quantity': 1.0,
      'unit_price': (picked['selling_price'] as num?)?.toDouble() ?? 0.0,
      'discount': 0.0,
      'discount_type': 'percent',
      'gst_pct': 0.0,
    };
    _applyCustDisc(line);
    setState(() => _lines.add(line));
    // After the row builds, focus its Qty field and select the text so typing
    // replaces the default. The Enter chain (wired in _lineRow) carries through
    // Price → Discount → back into this method to reopen the picker.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final c = _ctl(line);
      final qc = c['qtyCtrl'] as TextEditingController;
      qc.selection = TextSelection(baseOffset: 0, extentOffset: qc.text.length);
      (c['qtyFocus'] as FocusNode).requestFocus();
    });
  }

  // Bulk GST: one % for every line (0 or blank clears GST on all lines).
  Future<void> _bulkGstDialog() async {
    final first = _lines.where((l) => ((l['gst_pct'] as num?) ?? 0) > 0);
    final ctl = TextEditingController(text: first.isNotEmpty ? _q(first.first['gst_pct'] as num) : '18');
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('GST on all lines'),
        content: SizedBox(width: 300, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('The same GST % goes on every line. Leave it blank or 0 to remove GST from all lines. '
              'GST prints on the quotation only when at least one line has it.',
              style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
          const SizedBox(height: 12),
          TextField(
            controller: ctl,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(labelText: 'GST %', suffixText: '%'),
            onSubmitted: (_) => Navigator.of(c).pop(true),
          ),
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.of(c).pop(false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.of(c).pop(true), child: const Text('Apply')),
        ],
      ),
    );
    final v = (double.tryParse(ctl.text.trim()) ?? 0).clamp(0, 100).toDouble();
    ctl.dispose();
    if (ok != true) return;
    setState(() {
      for (final l in _lines) {
        l['gst_pct'] = v;
        (_ctl(l)['gstCtrl'] as TextEditingController).text = v > 0 ? _q(v) : '';
      }
    });
  }

  // Bulk discount: choose a type (Rs/%) applied to ALL lines, and optionally a
  // value. If a value is entered it's pushed to every line (overwriting); if
  // left blank only the type is applied and each line keeps its own value.
  Future<void> _bulkDiscountDialog() async {
    String type = _globalDiscType == 'percent' ? 'percent' : 'fixed';
    final valCtrl = TextEditingController();
    final applied = await showDialog<bool>(
      context: context,
      builder: (dctx) => StatefulBuilder(builder: (dctx, setModal) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        title: const Text('Discount All Lines', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Discount type', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          Row(children: [
            ChoiceChip(label: const Text('Rs (Fixed)'), selected: type == 'fixed', onSelected: (_) => setModal(() => type = 'fixed')),
            const SizedBox(width: 8),
            ChoiceChip(label: const Text('% (Percent)'), selected: type == 'percent', onSelected: (_) => setModal(() => type = 'percent')),
          ]),
          const SizedBox(height: 16),
          const Text('Value (optional)', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          TextField(
            controller: valCtrl,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(
              hintText: type == 'percent' ? 'e.g. 10 (applies 10% to all lines)' : 'e.g. 50 (applies Rs. 50 to all lines)',
              isDense: true,
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
            ),
          ),
          const SizedBox(height: 8),
          const Text('Leave value blank to change only the type on every line (each line keeps its own amount). Entering a value overwrites every line\u2019s discount.',
              style: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(dctx, true), child: const Text('Apply to all')),
        ],
      )),
    );
    if (applied != true) return;
    final raw = valCtrl.text.trim();
    final hasValue = raw.isNotEmpty;
    final value = double.tryParse(raw) ?? 0;
    setState(() {
      for (final l in _lines) {
        l['discount_type'] = type;
        if (hasValue) l['discount'] = value;
        // sync the row's controllers so the grid reflects the change
        final c = _ctl(l);
        if (hasValue) (c['discCtrl'] as TextEditingController).text = value.toString();
      }
    });
  }

  Widget _field(String label, Widget child) => child;

  /// Dense by design. This decoration is used by every line row, so 4px of
  /// vertical padding here is 4px x every line on screen — the difference
  /// between seeing 4 lines and seeing 9 on a 768px laptop.
  InputDecoration _dec() => InputDecoration(
        isDense: true,
        filled: true, fillColor: const Color(0xFFF8F9FA),
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(6), borderSide: BorderSide.none),
      );

  /// Header-field decoration: the label lives INSIDE the box, so each field
  /// costs ~18px less than a label stacked above an input.
  InputDecoration _decLabel(String label) => InputDecoration(
        labelText: label,
        labelStyle: const TextStyle(fontSize: 12, color: AppTheme.textSecondary),
        floatingLabelBehavior: FloatingLabelBehavior.always,
        isDense: true,
        filled: true, fillColor: const Color(0xFFF8F9FA),
        contentPadding: const EdgeInsets.fromLTRB(8, 14, 8, 6),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(6), borderSide: BorderSide.none),
      );
}
