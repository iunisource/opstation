// ignore_for_file: avoid_web_libraries_in_flutter
import '../../../core/widgets/journal_modal.dart';
import '../../../core/utils/void_filter.dart';
import 'dart:html' as html;
import 'dart:js_util' as js_util;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:intl/intl.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/search/text_search.dart';
import '../../../core/format/money.dart';
import '../../../core/pdf/ledger_pdf.dart';
import '../../../core/widgets/saving_overlay.dart';
import '../services/ledger_particulars.dart';
import '../widgets/price_check_dialog.dart';
import '../widgets/ledger_voucher_print_button.dart';
import '../../../core/widgets/ledger_font_control.dart';
import '../../../core/ledger_offline_save.dart';
import '../../../core/widgets/adaptive_table.dart';
import '../../../core/widgets/adaptive_master_detail.dart';
import '../../auth/auth_controller.dart';
import '../../../core/format/time_format.dart';
import '../../../core/widgets/adaptive_header_row.dart';

class ErpSupplierLedgerScreen extends ConsumerStatefulWidget {
  /// Account to open (global search / deep link) — wins over the last-viewed one.
  final String? focusId;
  const ErpSupplierLedgerScreen({super.key, this.focusId});
  @override
  ConsumerState<ErpSupplierLedgerScreen> createState() => _ErpSupplierLedgerScreenState();
}

class _ErpSupplierLedgerScreenState extends ConsumerState<ErpSupplierLedgerScreen> {
  /// The account to open: the route's focus (always current), else ?focus= in the URL.
  String? _urlFocus(String href, int qIdx) =>
      (widget.focusId != null && widget.focusId!.isNotEmpty)
          ? widget.focusId
          : (qIdx == -1 ? null : Uri.splitQueryString(href.substring(qIdx + 1))['focus']);

  List<Map<String, dynamic>> _suppliers = [];
  Map<String, dynamic>? _selectedSupplier;
  List<Map<String, dynamic>> _filteredSuppliers = [];
  bool _loadingCustomers = true;
  bool _showDropdown = false;
  int _highlightIndex = -1;
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();

  List<Map<String, dynamic>> _entries = [];
  List<String> _errors = [];
  bool _loading = false;

  DateTime? _dateFrom;
  DateTime? _dateTo;
  String _typeFilter = 'All';

  // Basic / Detailed view. Detailed shows each voucher's particulars (products,
  // rates, payment mode, cheque, other side of a journal…) under the description.
  bool _detailed = false;
  // Group Purchase Invoices that share a vendor invoice # under one subtotal.
  bool _groupVen = false;
  final Set<String> _collapsedGroups = {};
  Map<String, LedgerDetail> _particulars = {};
  bool _partLoading = false;
  int _partSeq = 0;
  final _entrySearchCtrl = TextEditingController();

  static const _types = ['All', 'Purchase Invoice', 'Purchase Return', 'Receipt (CRV)', 'Payment (CPV)', 'Journal (JV)'];

  double _fs = 1.0; // ledger text size, this user only
  bool _fullScroll = false; // true = the whole page scrolls (this user only)

  @override
  void initState() {
    super.initState();
    _fs = LedgerFont.load(ref.read(currentUserProvider)?.id);
    _fullScroll = LedgerFont.loadFullScroll(ref.read(currentUserProvider)?.id);
    try { _detailed = html.window.localStorage['supp_ledger_view'] == 'detailed'; } catch (_) {}
    try { _groupVen = html.window.localStorage['supp_ledger_group'] == '1'; } catch (_) {}
    _earlyRestore();
    _loadSuppliers();
    _loadFooterMsg();
    _searchCtrl.addListener(_onSearchChanged);
    _entrySearchCtrl.addListener(() => setState(() {}));
    _searchFocus.addListener(() { if (_searchFocus.hasFocus) setState(() { _showDropdown = true; if (_searchCtrl.text.isEmpty) _filteredSuppliers = _suppliers; }); });
  }

  @override
  void dispose() { _searchCtrl.dispose(); _searchFocus.dispose(); _entrySearchCtrl.dispose(); super.dispose(); }

  void _onSearchChanged() {
    setState(() {
      _highlightIndex = -1;
      _showDropdown = true;
      _filteredSuppliers = _suppliers.where((c) =>
          matchesQuery('${c['name'] ?? ''} ${c['code'] ?? ''}', _searchCtrl.text)).toList();
    });
  }

  // Once any account is selected (early restore or by the user) the
  // post-list restore must not override it.
  bool _restored = false;
  int _ledgerSeq = 0;

  /// Opens the target account IMMEDIATELY on open / refresh: the deep-link
  /// (?focus=<id>) or the last-viewed account is fetched on its own (one row)
  /// instead of waiting for the full supplier list to page in.
  Future<void> _earlyRestore() async {
    try {
      final orgId = _orgId; if (orgId == null) return;
      String? id;
      bool fromStorage = false;
      final href = html.window.location.href;
      final qIdx = href.indexOf('?');
      {
        final f = _urlFocus(href, qIdx);
        if (f != null && f.isNotEmpty) id = f;
      }
      final s = html.window.localStorage;
      if (id == null) {
        final cid = s['ledger_supplier_id'];
        if (cid == null || cid.isEmpty) return;
        id = cid; fromStorage = true;
      }
      final row = await Supabase.instance.client.from('suppliers')
          .select('id, name').eq('org_id', orgId).eq('id', id).maybeSingle();
      if (row == null || !mounted || _restored) return;
      if (fromStorage) {
        final dfStr = s['ledger_date_from'];
        final dtStr = s['ledger_date_to'];
        if (dfStr != null && dfStr.isNotEmpty) _dateFrom = DateTime.tryParse(dfStr);
        if (dtStr != null && dtStr.isNotEmpty) _dateTo = DateTime.tryParse(dtStr);
        final tf = s['ledger_type_filter'];
        if (tf != null && _types.contains(tf)) _typeFilter = tf;
      }
      _selectSupplier(Map<String, dynamic>.from(row));
    } catch (_) {/* fall back to the restore after the list loads */}
  }

  void _selectSupplier(Map<String, dynamic> c) {
    _restored = true;
    setState(() {
      _selectedSupplier = c; _entries = []; _showDropdown = false; _highlightIndex = -1;
      _searchCtrl.text = '${c['name']}${c['code'] != null ? ' (${c['code']})' : ''}';
    });
    _persist();
    _loadLedger(c['id'] as String);
  }

  String? get _orgId => ref.read(currentUserProvider)?.orgId;

  // Custom ledger footer message + company-name toggle (ERP admin settings).
  String _footerMsg = '';
  bool _showOrgName = true; // org.ledger_show_name_supplier (default show)
  Future<void> _loadFooterMsg() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final rows = await Supabase.instance.client.from('app_config').select('key, value')
          .eq('org_id', orgId).inFilter('key', ['org.ledger_msg_supplier_enabled', 'org.ledger_msg_supplier_text', 'org.ledger_show_name_supplier']);
      final cfg = <String, String>{}; for (final r in rows as List) { cfg[r['key'] as String] = r['value'] as String? ?? ''; }
      final on = (cfg['org.ledger_msg_supplier_enabled'] ?? 'false') == 'true';
      if (mounted) {
        setState(() {
        _footerMsg = on ? (cfg['org.ledger_msg_supplier_text'] ?? '') : '';
        _showOrgName = (cfg['org.ledger_show_name_supplier'] ?? 'true') != 'false';
      });
      }
    } catch (_) {}
  }

  Future<void> _loadSuppliers() async {
    final orgId = _orgId; if (orgId == null) { setState(() => _loadingCustomers = false); return; }
    try {
      final List<Map<String, dynamic>> all = [];
      int from = 0; const pageSize = 1000;
      while (true) {
        final page = await Supabase.instance.client.from('suppliers')
            .select('id, name').eq('org_id', orgId)
            .order('name').range(from, from + pageSize - 1);
        final list = List<Map<String, dynamic>>.from(page);
        all.addAll(list);
        if (list.length < pageSize) break;
        from += pageSize;
        if (from > 100000) break;
      }
      if (mounted) setState(() { _suppliers = all; _filteredSuppliers = _suppliers; _loadingCustomers = false; });
      _restoreState();
    } catch (e) {
      if (mounted) setState(() => _loadingCustomers = false);
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Suppliers load error: $e'), behavior: SnackBarBehavior.floating));
    }
  }

  void _restoreState() {
    if (_restored) return; // already opened by _earlyRestore
    try {
      // Global-search deep link: /erp/supplier-ledger?focus=<supplier_id>
      // takes priority over the saved (localStorage) selection.
      final href = html.window.location.href;
      final qIdx = href.indexOf('?');
      {
        final focusId = _urlFocus(href, qIdx);
        if (focusId != null && focusId.isNotEmpty) {
          final fm = _suppliers.where((c) => c['id'] == focusId).toList();
          if (fm.isNotEmpty) { _selectSupplier(fm.first); return; }
        }
      }
      final s = html.window.localStorage;
      final cid = s['ledger_supplier_id'];
      if (cid == null || cid.isEmpty) return;
      final m = _suppliers.where((c) => c['id'] == cid).toList();
      if (m.isEmpty) return;
      final dfStr = s['ledger_date_from'];
      final dtStr = s['ledger_date_to'];
      if (dfStr != null && dfStr.isNotEmpty) _dateFrom = DateTime.tryParse(dfStr);
      if (dtStr != null && dtStr.isNotEmpty) _dateTo = DateTime.tryParse(dtStr);
      final tf = s['ledger_type_filter'];
      if (tf != null && _types.contains(tf)) _typeFilter = tf;
      _selectSupplier(m.first);
    } catch (_) {}
  }

  void _persist() {
    try {
      final s = html.window.localStorage;
      if (_selectedSupplier != null) {
        s['ledger_supplier_id'] = _selectedSupplier!['id'] as String;
      } else {
        s.remove('ledger_supplier_id');
      }
      if (_dateFrom != null) {
        s['ledger_date_from'] = _dateFrom!.toIso8601String();
      } else {
        s.remove('ledger_date_from');
      }
      if (_dateTo != null) {
        s['ledger_date_to'] = _dateTo!.toIso8601String();
      } else {
        s.remove('ledger_date_to');
      }
      s['ledger_type_filter'] = _typeFilter;
    } catch (_) {}
  }

  /// Re-reads the open ledger from the server (new entries, balance).
  Future<void> _saveOffline() async {
    final orgId = _orgId;
    if (orgId == null) return;
    final keep = _selectedSupplier;
    await LedgerOfflineSave.run(
      context,
      noun: 'suppliers',
      allIds: [for (final c in _suppliers) c['id'] as String],
      findActive: () => LedgerOfflineSave.activeIds(orgId, 'purchase_invoices', 'supplier_id'),
      loadOne: (id) => _loadLedger(id),
      afterwards: () {
        if (keep != null && mounted) _selectSupplier(keep);
      },
    );
  }

  Future<void> _refresh() async {
    final id = _selectedSupplier?['id'] as String?;
    if (id == null) return;
    await _loadLedger(id);
  }

  Future<void> _loadLedger(String supplierId) async {
    // Supplier ledgers are intentionally CROSS-BRANCH: a supplier account is
    // common to the whole org, so no voucher is ever filtered out by the
    // currently-selected branch. (Payments/receipts/journals were already
    // branch-agnostic; purchase invoices & returns used to be branch-filtered,
    // which silently hid entries when the user switched branches.)
    final orgId = _orgId;
    if (orgId == null) return;
    final seq = ++_ledgerSeq;
    setState(() { _loading = true; _entries = []; _errors = []; _particulars = {}; _partSeq++; _partLoading = false; });
    final client = Supabase.instance.client;
    final List<Map<String, dynamic>> entries = [];
    final List<String> errors = [];

    String extractDate(Map v, List<String> fields) {
      for (final f in fields) {
        final val = v[f];
        if (val == null) continue;
        String? s;
        if (val is String && val.isNotEmpty) {
          s = val;
        } else if (val is DateTime) s = val.toIso8601String();
        else { final t = val.toString(); if (t.isNotEmpty && t != 'null') s = t; }
        if (s != null && DateTime.tryParse(s) != null) return s;
      }
      return '';
    }

    // Sections run IN PARALLEL (they only append to entries/errors).
    Future<void> secPI() async {
    // 1. Purchase Invoices -> Credit (increases what we owe the supplier)
    // POSTED (locked) invoices only: drafts have no GL and must not appear as
    // liabilities in the ledger (PI-2026-0048 showed while still a draft).
    try {
      final siQ = client.from('purchase_invoices').select('*')
          .eq('org_id', orgId).eq('supplier_id', supplierId)
          .eq('is_locked', true).not('is_voided', 'is', true);
      final sis = await siQ;
      for (final si in sis as List) {
        final total = ((si['total'] ?? si['total_amount'] ?? si['grand_total'] ?? si['net_amount']) as num?)?.toDouble() ?? 0;
        final vno = ((si['invoice_number'] ?? si['voucher_number'] ?? si['si_number'] ?? '') as String);
        final date = extractDate(si as Map, const ['voucher_date', 'invoice_date', 'si_date', 'date', 'posted_at', 'created_at']);
        if (total > 0) {
          entries.add({
            'date': date, 'voucher': vno,
            // Prefer the typed description and the supplier's own invoice number.
            // "Purchase Invoice PI-2026-0001" repeated the Voucher column and told
            // the reader nothing; the vendor's number is what reconciles against
            // their statement.
            'description': () {
              final rem = (si['remarks'] as String?)?.trim() ?? '';
              final d = (si['description'] as String?)?.trim() ?? '';
              final ven = (si['vendor_invoice_no'] as String?)?.trim() ?? '';
              final parts = <String>[
                if (rem.isNotEmpty) rem,
                if (d.isNotEmpty) d,
                if (ven.isNotEmpty) 'Vendor Inv #' + ven,
              ];
              if (parts.isEmpty) {
                return vno.isNotEmpty ? 'Purchase Invoice ' + vno : 'Purchase Invoice';
              }
              return parts.join('  ·  ');
            }(),
            'debit': 0.0, 'credit': total, 'id': si['id'] as String?, 'type': 'Purchase Invoice',
            'vendor_inv': ((si['vendor_invoice_no'] as String?) ?? '').trim(),
          });
        }
      }
    } catch (e) { errors.add('SI: ' + e.toString()); }
    }

    Future<void> secPR() async {
    // 3. Purchase Return Invoices -> Debit (reduces what we owe)
    for (final tbl in const ['purchase_return_invoices', 'sale_return_invoices', 'sales_returns', 'sale_returns', 'sri_vouchers', 'srn_vouchers', 'sri']) {
      try {
        final q = client.from(tbl).select('*')
            .eq('org_id', orgId).eq('supplier_id', supplierId);
        final rows = await q;
        for (final sr in rows) {
          // A voided return is reversed in the books (nets to zero): keep it off the ledger.
          if (sr['is_voided'] == true) continue;
          final total = ((sr['total'] ?? sr['total_amount'] ?? sr['grand_total'] ?? sr['amount'] ?? sr['net_amount'] ?? sr['return_total'] ?? sr['refund_amount'] ?? sr['value'] ?? sr['subtotal']) as num?)?.toDouble() ?? 0;
          final vno = ((sr['invoice_number'] ?? sr['return_number'] ?? sr['srn_number'] ?? sr['sri_number'] ?? sr['voucher_number'] ?? sr['return_no'] ?? '') as String);
          final date = extractDate(sr as Map, const ['return_date', 'invoice_date', 'voucher_date', 'sri_date', 'srn_date', 'date', 'posted_at', 'created_at']);
          if (total > 0) {
            entries.add({
              'date': date, 'voucher': vno,
              'description': vno.isNotEmpty ? 'Purchase Return ' + vno : 'Purchase Return',
              'debit': total, 'credit': 0.0, 'id': sr['id'] as String?, 'type': 'Purchase Return',
            });
          }
        }
        break;
      } catch (e) { errors.add('PRI: ' + e.toString()); continue; }
    }
    }
    // A supplier simply having no purchase returns is normal — no banner for that.

    Future<void> secCRV() async {
    // 4. CRV -> Credit (receipt/refund from supplier increases what we owe them)
    // This party's lines first, then only THEIR posted headers.
    try {
      final crvLines = await client.from('crv_voucher_lines')
          .select('amount, description, voucher_id')
          .eq('account_id', supplierId).eq('account_type', 'supplier');
      final crvIds = (crvLines as List).map((l) => l['voucher_id'] as String).toSet().toList();
      if (crvIds.isNotEmpty) {
        final crvVouchers = await _headersById('crv_vouchers', crvIds, orgId);
        final crvMap = {for (final v in crvVouchers) v['id'] as String: v};
        for (final line in crvLines as List) {
          final v = crvMap[line['voucher_id'] as String]; if (v == null) continue;
          final date = extractDate(v as Map, const ['voucher_date', 'value_date', 'transaction_date', 'date', 'posted_at', 'posted_date', 'created_at', 'created_date', 'updated_at']);
          entries.add({
            'date': date,
            'voucher': (v['voucher_number'] as String?) ?? '',
            'description': 'Receipt — ' + ((line['description'] as String?) ?? (v['voucher_number'] as String? ?? '')),
            'debit': 0.0, 'credit': (line['amount'] as num?)?.toDouble() ?? 0,
            'id': v['id'] as String?, 'type': 'Receipt (CRV)',
          });
        }
      }
    } catch (e) { errors.add('CRV: ' + e.toString()); }
    }

    Future<void> secCPV() async {
    // 5. CPV -> Debit (we paid supplier, reducing what we owe)
    try {
      final cpvLines = await client.from('cpv_voucher_lines')
          .select('amount, description, voucher_id')
          .eq('account_id', supplierId).eq('account_type', 'supplier');
      final cpvIds = (cpvLines as List).map((l) => l['voucher_id'] as String).toSet().toList();
      if (cpvIds.isNotEmpty) {
        final cpvVouchers = await _headersById('cpv_vouchers', cpvIds, orgId);
        final cpvMap = {for (final v in cpvVouchers) v['id'] as String: v};
        for (final line in cpvLines as List) {
          final v = cpvMap[line['voucher_id'] as String]; if (v == null) continue;
          final date = extractDate(v as Map, const ['voucher_date', 'value_date', 'transaction_date', 'date', 'posted_at', 'posted_date', 'created_at', 'created_date', 'updated_at']);
          entries.add({
            'date': date,
            'voucher': (v['voucher_number'] as String?) ?? '',
            'description': 'Payment — ' + ((line['description'] as String?) ?? (v['voucher_number'] as String? ?? '')),
            'debit': (line['amount'] as num?)?.toDouble() ?? 0,
            'credit': 0.0, 'id': v['id'] as String?, 'type': 'Payment (CPV)',
          });
        }
      }
    } catch (e) { errors.add('CPV: ' + e.toString()); }
    }

    Future<void> secJV() async {
    // 6. Journal Vouchers (JV) touching this party (posted only)
    try {
      final jvLines = await client.from('journal_lines')
          .select('entry_id, debit, credit, description, party_id, account_type')
          .eq('party_id', supplierId);
      final jvIds = (jvLines as List).map((l) => l['entry_id'] as String).toSet().toList();
      final jvHeaders = jvIds.isEmpty ? const <Map<String, dynamic>>[] : await _headersById('journal_entries', jvIds, orgId,
          select: '*',
          refTypes: const ['jv', 'opening_jv', 'opening_balance', 'jobwork', 'jobwork_void']);
      // Voided JVs and their reversals are left out (back-office; they net to zero).
      final jvMap = {for (final v in jvHeaders) if (!isVoidPair(v)) v['id'] as String: v};
      if (jvMap.isNotEmpty) {
        for (final line in jvLines as List) {
          final v = jvMap[line['entry_id'] as String]; if (v == null) continue;
          final refType = (v['reference_type'] as String?) ?? 'jv';
          final isOpening = refType == 'opening_jv' || refType == 'opening_balance';
          final isJobwork = refType == 'jobwork' || refType == 'jobwork_void';
          final date = extractDate(v as Map, const ['entry_date', 'posted_at', 'created_at']);
          final vno = (v['entry_number'] as String?) ?? '';
          final lineDesc = (line['description'] as String?) ?? '';
          final prefix = isOpening ? 'Opening Balance — ' : (isJobwork ? 'Job-work — ' : 'Journal — ');
          final type = isOpening ? 'Opening Balance' : (isJobwork ? 'Job-work Fee' : 'Journal (JV)');
          entries.add({
            'date': date, 'voucher': vno,
            'description': prefix + (lineDesc.isNotEmpty ? lineDesc : (v['description'] as String? ?? vno)),
            'debit': (line['debit'] as num?)?.toDouble() ?? 0,
            'credit': (line['credit'] as num?)?.toDouble() ?? 0,
            'id': v['id'] as String?, 'type': type,
          });
        }
      }
    } catch (e) { errors.add('JV: ' + e.toString()); }
    }

    await Future.wait([secPI(), secPR(), secCRV(), secCPV(), secJV()]);
    if (!mounted || seq != _ledgerSeq) return; // a newer selection took over

    // Opening balance first on its day, then the rest by date.
    String dayOf(Map<String, dynamic> e) { final d = e['date'] as String; return d.length > 10 ? d.substring(0, 10) : d; }
    entries.sort((a, b) {
      final day = dayOf(a).compareTo(dayOf(b));
      if (day != 0) return day;
      final oa = (a['type'] as String? ?? '') == 'Opening Balance' ? 0 : 1;
      final ob = (b['type'] as String? ?? '') == 'Opening Balance' ? 0 : 1;
      if (oa != ob) return oa.compareTo(ob);
      return (a['date'] as String).compareTo(b['date'] as String);
    });
    double bal = 0;
    // Sign convention: balance = debit - credit, so a PAYABLE (we owe the
    // supplier) shows NEGATIVE and an ADVANCE (we prepaid) shows POSITIVE —
    // matching the old ERP / how the team reconciles.
    for (final e in entries) { bal += (e['debit'] as double) - (e['credit'] as double); e['balance'] = bal; }
    setState(() { _entries = entries; _loading = false; _errors = errors; });
    if (_detailed) _loadParticulars();
  }

  /// Posted voucher headers for [ids], fetched in chunks (keeps URLs short).
  Future<List<Map<String, dynamic>>> _headersById(String table, List<String> ids, String orgId,
      {String select = '*', List<String>? refTypes}) async {
    final client = Supabase.instance.client;
    final chunks = <List<String>>[];
    for (var i = 0; i < ids.length; i += 150) {
      chunks.add(ids.sublist(i, i + 150 > ids.length ? ids.length : i + 150));
    }
    final res = await Future.wait(chunks.map((c) {
      var q = client.from(table).select(select).eq('org_id', orgId).eq('status', 'posted').inFilter('id', c);
      if (refTypes != null) q = q.inFilter('reference_type', refTypes);
      return q;
    }));
    return [for (final r in res) ...List<Map<String, dynamic>>.from(r as List)];
  }

  // ── Basic / Detailed view ────────────────────────────────────────────────
  Future<void> _loadParticulars() async {
    final party = _selectedSupplier?['id'] as String?;
    if (party == null || _entries.isEmpty) return;
    final seq = ++_partSeq;
    setState(() => _partLoading = true);
    final res = await LedgerParticulars.load(_entries);
    if (!mounted || seq != _partSeq) return;
    setState(() { _particulars = res; _partLoading = false; });
  }

  void _setDetailed(bool v) {
    if (v == _detailed) return;
    setState(() => _detailed = v);
    try { html.window.localStorage['supp_ledger_view'] = v ? 'detailed' : 'basic'; } catch (_) {}
    if (v && _particulars.isEmpty && _entries.isNotEmpty) _loadParticulars();
  }

  Widget _viewToggle() {
    Widget seg(String label, bool value) {
      final on = _detailed == value;
      return InkWell(
        onTap: () => _setDetailed(value),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          color: on ? AppTheme.primary : Colors.white,
          child: Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: on ? Colors.white : AppTheme.textSecondary)),
        ),
      );
    }
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Container(
        decoration: BoxDecoration(borderRadius: BorderRadius.circular(6), border: Border.all(color: AppTheme.border)),
        clipBehavior: Clip.antiAlias,
        child: Row(mainAxisSize: MainAxisSize.min, children: [seg('Basic', false), seg('Detailed', true)]),
      ),
      if (_detailed && _partLoading) const Padding(
        padding: EdgeInsets.only(left: 8),
        child: SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
      ),
    ]);
  }

  LedgerDetail? _detailOf(Map<String, dynamic> e) =>
      _detailed ? _particulars[LedgerParticulars.keyOf(e)] : null;

  String _particularsOf(Map<String, dynamic> e) => _detailOf(e)?.text ?? '';

  Widget _descCell(Map<String, dynamic> e) {
    final desc = (e['description'] as String?) ?? '';
    if (!_detailed) {
      return Text(desc, style: const TextStyle(fontSize: 12), overflow: TextOverflow.ellipsis);
    }
    final d = _detailOf(e);
    if (d == null || d.isEmpty) {
      return Text(desc, style: const TextStyle(fontSize: 12));
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      if (desc.isNotEmpty) Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Text(desc, style: const TextStyle(fontSize: 12)),
      ),
      LedgerParticulars.table(d),
    ]);
  }

  /// Detailed view in Print / Share: the voucher's products as a grid.
  ({List<LedgerSubRow> items, String extras})? _pdfDetail(Map<String, dynamic> e) {
    final d = _detailOf(e);
    if (d == null || d.isEmpty) return null;
    return (
      items: [
        for (final r in d.rows)
          LedgerSubRow(
            r.free ? '${r.name} (free)' : r.name,
            LedgerParticulars.qty(r.qty),
            r.free ? '-' : money(r.rate),
            r.discount >= 0.01 ? money(r.discount) : '',
            r.free ? '-' : money(r.amount),
          ),
      ],
      extras: d.extras.join('  ·  '),
    );
  }

  /// Description for Print / Share / Excel: adds the particulars in Detailed view.
  String _exportDesc(Map<String, dynamic> e) {
    final desc = (e['description'] as String?) ?? '';
    final part = _particularsOf(e);
    if (part.isEmpty) return desc;
    return desc.isEmpty ? part : '$desc — $part';
  }

  // ── Group by vendor invoice ──────────────────────────────────────────────
  void _setGroupVen(bool v) {
    setState(() => _groupVen = v);
    try { html.window.localStorage['supp_ledger_group'] = v ? '1' : '0'; } catch (_) {}
  }

  Widget _groupToggle() {
    final on = _groupVen;
    return Tooltip(
      message: 'Gather Purchase Invoices with the same vendor invoice # under one subtotal',
      child: InkWell(
        onTap: () => _setGroupVen(!on),
        borderRadius: BorderRadius.circular(6),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: on ? AppTheme.primary.withOpacity(0.1) : Colors.white,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: on ? AppTheme.primary : AppTheme.border),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(on ? Icons.check_box : Icons.check_box_outline_blank, size: 15, color: on ? AppTheme.primary : AppTheme.textSecondary),
            const SizedBox(width: 6),
            Text('Group by vendor invoice',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: on ? AppTheme.primary : AppTheme.textSecondary)),
          ]),
        ),
      ),
    );
  }

  /// Purchase Invoices that share a vendor invoice # (2 or more, same
  /// supplier ledger) are gathered together at the first one's position.
  /// [withHeader] (the on-screen table) adds a collapsible header row; exports
  /// get the invoices plus a subtotal row. Each invoice keeps its own running
  /// balance, so balances and totals are unchanged.
  List<Map<String, dynamic>> _grouped(List<Map<String, dynamic>> display, {bool withHeader = false}) {
    if (!_groupVen) return display;
    String keyOf(Map<String, dynamic> e) => e['type'] == 'Purchase Invoice'
        ? ((e['vendor_inv'] as String?) ?? '').trim().toLowerCase()
        : '';
    final counts = <String, int>{};
    for (final e in display) {
      final k = keyOf(e);
      if (k.isNotEmpty) counts[k] = (counts[k] ?? 0) + 1;
    }
    final done = <String>{};
    final out = <Map<String, dynamic>>[];
    for (final e in display) {
      final k = keyOf(e);
      if (k.isEmpty || (counts[k] ?? 0) < 2) { out.add(e); continue; }
      if (!done.add(k)) continue;
      final members = [for (final m in display) if (keyOf(m) == k) m];
      final ven = ((members.first['vendor_inv'] as String?) ?? '').trim();
      var dr = 0.0, cr = 0.0;
      for (final m in members) { dr += m['debit'] as double; cr += m['credit'] as double; }
      final collapsed = withHeader && _collapsedGroups.contains(k);
      if (withHeader) {
        out.add({'_kind': 'group', 'key': k, 'ven': ven, 'count': members.length, 'debit': dr, 'credit': cr, 'collapsed': collapsed});
      }
      if (!collapsed) {
        for (final m in members) { out.add({...m, '_child': true}); }
        out.add({'_kind': 'sub', 'key': k, 'ven': ven, 'debit': dr, 'credit': cr});
      }
    }
    return out;
  }

  /// Cell for a group header / subtotal row; null for ordinary entries.
  Widget? _synthCell(Map<String, dynamic> e, String col) {
    final kind = e['_kind'] as String?;
    if (kind == null) return null;
    final isGroup = kind == 'group';
    final ven = e['ven'] as String? ?? '';
    final dr = (e['debit'] as double?) ?? 0, cr = (e['credit'] as double?) ?? 0;
    final collapsed = e['collapsed'] == true;
    const blue = Color(0xFF1E3A8A);
    switch (col) {
      case 'voucher':
        return isGroup
            ? InkWell(
                onTap: () => setState(() {
                  final k = e['key'] as String;
                  if (!_collapsedGroups.remove(k)) _collapsedGroups.add(k);
                }),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(collapsed ? Icons.chevron_right : Icons.expand_more, size: 18, color: blue),
                  Text('${e['count']} vouchers', style: const TextStyle(fontSize: 11, color: blue, fontWeight: FontWeight.w700)),
                ]),
              )
            : const SizedBox.shrink();
      case 'desc':
        return Text(
          isGroup ? 'Vendor Inv #$ven' : 'Vendor Inv #$ven total',
          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: blue),
        );
      case 'type':
        return Align(
          alignment: Alignment.centerLeft,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
            decoration: BoxDecoration(color: blue.withOpacity(0.1), borderRadius: BorderRadius.circular(4)),
            child: Text(isGroup ? 'Group' : 'Subtotal', style: const TextStyle(fontSize: 9, color: blue, fontWeight: FontWeight.w700)),
          ),
        );
      case 'debit':
        return (!isGroup || collapsed) && dr > 0
            ? Text('Rs. ${money(dr)}', textAlign: TextAlign.right, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: blue))
            : const SizedBox.shrink();
      case 'credit':
        return (!isGroup || collapsed) && cr > 0
            ? Text('Rs. ${money(cr)}', textAlign: TextAlign.right, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: blue))
            : const SizedBox.shrink();
      default:
        return const SizedBox.shrink();
    }
  }

  List<Map<String, dynamic>> get _displayEntries {
    var list = _entries.where((e) {
      if (_typeFilter != 'All' && e['type'] != _typeFilter) return false;
      final ds = e['date'] as String? ?? '';
      if (ds.length >= 10) {
        final d = DateTime.tryParse(ds);
        if (d != null) {
          if (_dateFrom != null && d.isBefore(_dateFrom!)) return false;
          if (_dateTo != null && d.isAfter(_dateTo!.add(const Duration(days: 1)))) return false;
        }
      }
      if (!matchesQuery('${e['description']} ${e['voucher']} ${_particularsOf(e)}', _entrySearchCtrl.text)) return false;
      return true;
    }).toList();
    // Running balance for the filtered view. With a From date (and no type /
    // search filter) it starts from the balance brought forward, so the last
    // balance is the real balance on the To date.
    double rb = (_dateFrom != null && _plainView) ? _openingBal : 0;
    return list.map((e) { rb += (e['debit'] as double) - (e['credit'] as double); return {...e, 'display_balance': rb}; }).toList();
  }

  bool get _dated => _dateFrom != null || _dateTo != null;
  bool get _plainView => _typeFilter == 'All' && _entrySearchCtrl.text.trim().isEmpty;
  DateTime? _entryDate(Map<String, dynamic> e) {
    final ds = e['date'] as String? ?? '';
    return ds.length >= 10 ? DateTime.tryParse(ds) : null;
  }

  /// Balance brought forward: every entry before the From date.
  double get _openingBal {
    if (_dateFrom == null) return 0;
    double b = 0;
    for (final e in _entries) {
      final d = _entryDate(e);
      if (d != null && d.isBefore(_dateFrom!)) b += (e['debit'] as double) - (e['credit'] as double);
    }
    return b;
  }

  /// Totals from the start of the ledger up to the To date (or today).
  (double, double) get _uptoTotals {
    double dr = 0, cr = 0;
    for (final e in _entries) {
      final d = _entryDate(e);
      if (_dateTo != null && d != null && d.isAfter(_dateTo!.add(const Duration(days: 1)))) continue;
      dr += e['debit'] as double;
      cr += e['credit'] as double;
    }
    return (dr, cr);
  }

  String get _uptoLabel => _dateTo == null ? 'today' : DateFormat('d MMM yy').format(_dateTo!);
  String get _fromLabel => _dateFrom == null ? '' : DateFormat('d MMM yy').format(_dateFrom!);

  Widget _scrollToggle() => LedgerScrollToggle(full: _fullScroll, onChanged: (v) {
        setState(() => _fullScroll = v);
        LedgerFont.saveFullScroll(ref.read(currentUserProvider)?.id, v);
      });

  /// Partial: fills the space left. Full: a fixed block, because the page scrolls.
  Widget _grow(Widget w) => _fullScroll ? SizedBox(height: 320, child: w) : Expanded(child: w);
  Widget _growTable(Widget w) => _fullScroll ? SizedBox(width: double.infinity, child: w) : Expanded(child: w);

  /// The screen body. Full: one scrolling page. Partial: fixed header, the table scrolls inside.
  Widget _page(List<Widget> kids) => _fullScroll
      ? SingleChildScrollView(child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: kids))
      : Column(crossAxisAlignment: CrossAxisAlignment.start, children: kids);

  Widget _fontControl() => LedgerFontControl(scale: _fs, onChanged: (v) {
        setState(() => _fs = v);
        LedgerFont.save(ref.read(currentUserProvider)?.id, v);
      });

  /// The supplier picker: one button that shows who is selected and opens a large search window.
  Widget _supplierButton() {
    final c = _selectedSupplier;
    final label = c == null ? 'Select supplier' : '${c['name'] ?? ''}${c['code'] != null ? ' (${c['code']})' : ''}';
    return Row(children: [
      Expanded(
        child: OutlinedButton.icon(
          onPressed: _loadingCustomers ? null : _pickSupplier,
          icon: _loadingCustomers
              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.local_shipping_outlined, size: 18),
          label: Text(_loadingCustomers ? 'Loading suppliers…' : label, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, fontWeight: c == null ? FontWeight.w500 : FontWeight.w700)),
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, 46),
            backgroundColor: Colors.white,
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.symmetric(horizontal: 14),
          ),
        ),
      ),
      if (c != null)
        IconButton(
          tooltip: 'Clear supplier',
          icon: const Icon(Icons.close, size: 16),
          onPressed: () {
            setState(() { _selectedSupplier = null; _entries = []; _searchCtrl.clear(); _showDropdown = false; });
            try { html.window.localStorage.remove('ledger_supplier_id'); } catch (_) {}
          },
        ),
    ]);
  }

  Future<void> _pickSupplier() async {
    final picked = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => _SupplierPickerDialog(suppliers: _suppliers, selectedId: _selectedSupplier?['id'] as String?),
    );
    if (picked != null && mounted) _selectSupplier(picked);
  }

  @override
  Widget build(BuildContext context) {
    final display = _displayEntries;
    final opening = _openingBal;
    final (allDr, allCr) = _uptoTotals;
    final closing = allDr - allCr;
    double totalDebit = 0, totalCredit = 0;
    for (final e in display) { totalDebit += e['debit'] as double; totalCredit += e['credit'] as double; }
    final netBal = totalDebit - totalCredit; // payable negative, advance positive

    return GestureDetector(
      onTap: () { if (_showDropdown) setState(() => _showDropdown = false); },
      child: Container(
        color: AppTheme.background, padding: context.pagePadding,
        child: _page([
          // Desktop: title left, actions hard right (a Wrap with spaceBetween
          // collapses to "buttons hugging the title" once the title is narrow).
          // Mobile: title on its own line, actions wrapping beneath.
          // Desktop: title left, actions pinned hard right. Mobile: title on its
          // own line with the actions wrapping beneath it.
          if (context.isMobile) ...[
            const Text('Supplier Ledger', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
            const Text('All Branches',
                style: TextStyle(color: AppTheme.textSecondary, fontSize: 13)),
            if (_selectedSupplier != null && _entries.isNotEmpty) ...[
              const SizedBox(height: 10),
              Wrap(spacing: 8, runSpacing: 8, children: [
                  PriceCheckButton(mode: PriceCheckMode.purchase, partyId: _selectedSupplier!['id'] as String, partyName: '${_selectedSupplier!['name'] ?? ''}'),
                  OutlinedButton.icon(
                    icon: _loading
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.refresh, size: 16),
                    label: const Text('Refresh', style: TextStyle(fontSize: 12)),
                    onPressed: _loading ? null : _refresh,
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10)),
                  ),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.cloud_download_outlined, size: 16),
                    label: const Text('Save offline', style: TextStyle(fontSize: 12)),
                    onPressed: _loading ? null : _saveOffline,
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10)),
                  ),
                  _agingButton(),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.print_outlined, size: 16),
                    label: const Text('Print / PDF', style: TextStyle(fontSize: 12)),
                    onPressed: _printLedger,
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10)),
                  ),
                  OutlinedButton.icon(
                    icon: Icon(Icons.share_outlined, size: 16, color: Colors.teal.shade700),
                    label: Text('Share', style: TextStyle(fontSize: 12, color: Colors.teal.shade700)),
                    onPressed: _shareLedger,
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10), side: BorderSide(color: Colors.teal.shade300)),
                  ),
                  OutlinedButton.icon(
                    icon: Icon(Icons.table_chart_outlined, size: 16, color: Colors.green.shade700),
                    label: Text('Export Excel', style: TextStyle(fontSize: 12, color: Colors.green.shade700)),
                    onPressed: _exportCsv,
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      side: BorderSide(color: Colors.green.shade300)),
                  ),
                ]),
            ],
          ] else
            LayoutBuilder(builder: (_, cc) {
              final narrow = cc.maxWidth < 640;
              final titleBlock = Column(crossAxisAlignment: CrossAxisAlignment.start, children: const [
                Text('Supplier Ledger', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800)),
                Text('All Branches', style: TextStyle(color: AppTheme.textSecondary, fontSize: 13)),
              ]);
              final actions = (_selectedSupplier != null && _entries.isNotEmpty)
                ? Wrap(spacing: 8, runSpacing: 8, children: [
                  PriceCheckButton(mode: PriceCheckMode.purchase, partyId: _selectedSupplier!['id'] as String, partyName: '${_selectedSupplier!['name'] ?? ''}'),
                  OutlinedButton.icon(
                    icon: _loading
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.refresh, size: 16),
                    label: const Text('Refresh', style: TextStyle(fontSize: 12)),
                    onPressed: _loading ? null : _refresh,
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10)),
                  ),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.cloud_download_outlined, size: 16),
                    label: const Text('Save offline', style: TextStyle(fontSize: 12)),
                    onPressed: _loading ? null : _saveOffline,
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10)),
                  ),
                  _agingButton(),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.print_outlined, size: 16),
                    label: const Text('Print / PDF', style: TextStyle(fontSize: 12)),
                    onPressed: _printLedger,
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10)),
                  ),
                  OutlinedButton.icon(
                    icon: Icon(Icons.share_outlined, size: 16, color: Colors.teal.shade700),
                    label: Text('Share', style: TextStyle(fontSize: 12, color: Colors.teal.shade700)),
                    onPressed: _shareLedger,
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10), side: BorderSide(color: Colors.teal.shade300)),
                  ),
                  OutlinedButton.icon(
                    icon: Icon(Icons.table_chart_outlined, size: 16, color: Colors.green.shade700),
                    label: Text('Export Excel', style: TextStyle(fontSize: 12, color: Colors.green.shade700)),
                    onPressed: _exportCsv,
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      side: BorderSide(color: Colors.green.shade300)),
                  ),
                ])
                : const SizedBox.shrink();
              if (narrow) {
                return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  titleBlock, const SizedBox(height: 10), actions,
                ]);
              }
              return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                titleBlock, const Spacer(), actions,
              ]);
            }),
          const SizedBox(height: 16),
          if (_errors.isNotEmpty) Container(
            margin: const EdgeInsets.only(bottom: 12),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: Colors.orange.shade50, borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.orange.shade300)),
            child: Row(children: [
              Icon(Icons.warning_amber_rounded, color: Colors.orange.shade700, size: 18),
              const SizedBox(width: 8),
              Expanded(child: Text(_errors.join(' | '), style: TextStyle(fontSize: 11, color: Colors.orange.shade900))),
              IconButton(icon: Icon(Icons.close, size: 14, color: Colors.orange.shade700), onPressed: () => setState(() => _errors = []), padding: EdgeInsets.zero, constraints: const BoxConstraints()),
            ]),
          ),
          // Search + date range. On a phone the 340px search plus the date button did not
          // fit the screen; now the search takes the width and the filters wrap beneath it.
          // Supplier search, date range and the three totals share ONE row on a
          // wide screen (more room for the entries below); phones keep the stacked layout.
          Builder(builder: (context) {
            final searchCol = _supplierButton();
            final trailingWidgets = <Widget>[
            if (_selectedSupplier != null) ...[
              OutlinedButton.icon(
                icon: const Icon(Icons.date_range, size: 14),
                label: Text(
                  (_dateFrom != null || _dateTo != null)
                    ? '${_dateFrom != null ? DateFormat('d MMM yy').format(_dateFrom!) : '...'}  →  ${_dateTo != null ? DateFormat('d MMM yy').format(_dateTo!) : '...'}'
                    : 'Date Range', style: const TextStyle(fontSize: 12)),
                onPressed: () async {
                  final picked = await showDateRangePicker(
                    context: context, firstDate: DateTime(2020),
                    lastDate: DateTime.now().add(const Duration(days: 365)),
                    initialDateRange: (_dateFrom != null && _dateTo != null) ? DateTimeRange(start: _dateFrom!, end: _dateTo!) : null,
                  );
                  if (picked != null) setState(() { _dateFrom = picked.start; _dateTo = picked.end; });
                },
                style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8)),
              ),
              if (_dateFrom != null || _dateTo != null) ...[
                TextButton(onPressed: () => setState(() { _dateFrom = null; _dateTo = null; }), child: const Text('Clear', style: TextStyle(fontSize: 12))),
              ],
            ],
            ];
            final showStats = _selectedSupplier != null && _entries.isNotEmpty;
            final stats = <Widget>[
              _Stat(label: _dated ? 'Debit · selected period' : 'Total Debit', value: 'Rs. ${money(totalDebit)}', color: AppTheme.primary),
              _Stat(label: _dated ? 'Credit · selected period' : 'Total Credit', value: 'Rs. ${money(totalCredit)}', color: Colors.green.shade700),
              _Stat(label: _dated ? 'Net · selected period' : netBal <= 0 ? 'Net Payable' : 'Net Advance', value: 'Rs. ${money(netBal)}', color: netBal < 0 ? AppTheme.danger : Colors.green.shade700),
            ];
            if (context.isMobile || MediaQuery.of(context).size.width < 1000) {
              return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                AdaptiveFilterRow(searchWidth: 340, search: searchCol, trailing: trailingWidgets),
                if (showStats) ...[const SizedBox(height: 12), AdaptiveKpiRow(children: stats)],
              ]);
            }
            return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(width: 340, child: searchCol),
              if (trailingWidgets.isNotEmpty) ...[
                const SizedBox(width: 10),
                Padding(padding: const EdgeInsets.only(top: 2), child: Row(mainAxisSize: MainAxisSize.min, children: trailingWidgets)),
              ],
              if (showStats) ...[
                const SizedBox(width: 14),
                Expanded(child: Row(children: [
                  for (var i = 0; i < stats.length; i++) ...[
                    if (i > 0) const SizedBox(width: 10),
                    Expanded(child: stats[i]),
                  ],
                ])),
              ],
            ]);
          }),
          if (_selectedSupplier != null && _entries.isNotEmpty) ...[
            // A date range also shows the ledger from its very beginning.
            if (_dated) ...[
              const SizedBox(height: 8),
              AdaptiveKpiRow(children: [
                if (_dateFrom != null)
                  _Stat(label: 'Opening · before $_fromLabel', value: 'Rs. ${money(opening)}', color: AppTheme.textSecondary),
                _Stat(label: 'Debit · from beginning', value: 'Rs. ${money(allDr)}', color: AppTheme.primary),
                _Stat(label: 'Credit · from beginning', value: 'Rs. ${money(allCr)}', color: Colors.green.shade700),
                _Stat(label: 'Balance as of $_uptoLabel', value: 'Rs. ${money(closing)}', color: closing < 0 ? AppTheme.danger : Colors.green.shade700),
              ]),
            ],
            const SizedBox(height: 10),
            Row(children: [
              Expanded(child: TextField(controller: _entrySearchCtrl, decoration: const InputDecoration(hintText: 'Search entries...', prefixIcon: Icon(Icons.search, size: 16), isDense: true, contentPadding: EdgeInsets.symmetric(vertical: 8)))),
              const SizedBox(width: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(6), border: Border.all(color: AppTheme.border)),
                child: DropdownButtonHideUnderline(child: DropdownButton<String>(
                  value: _typeFilter, isDense: true,
                  items: _types.map((t) => DropdownMenuItem(value: t, child: Text(t, style: const TextStyle(fontSize: 12)))).toList(),
                  onChanged: (v) { setState(() => _typeFilter = v ?? 'All'); _persist(); },
                )),
              ),
              if (!context.isMobile) ...[const SizedBox(width: 10), _viewToggle(), const SizedBox(width: 10), _groupToggle(), const SizedBox(width: 10), _fontControl(), const SizedBox(width: 10), _scrollToggle()],
            ]),
            if (context.isMobile) Padding(padding: const EdgeInsets.only(top: 8), child: Wrap(spacing: 10, runSpacing: 8, children: [_viewToggle(), _groupToggle(), _fontControl(), _scrollToggle()])),
            const SizedBox(height: 12),
          ],
          if (_loading) _grow(const Center(child: CircularProgressIndicator()))
          else if (_selectedSupplier == null) _grow(Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.person_search_outlined, size: 52, color: AppTheme.textSecondary.withOpacity(0.3)),
            const SizedBox(height: 12),
            const Text('Search and select a supplier to view their ledger', style: TextStyle(color: AppTheme.textSecondary, fontSize: 14)),
          ])))
          else _growTable(LedgerFont.scaled(_fs, AdaptiveTable<Map<String, dynamic>>(
            fullScroll: _fullScroll,
            rows: _grouped(display, withHeader: true),
            rowAlignment: _detailed ? CrossAxisAlignment.start : CrossAxisAlignment.center,
            empty: const Center(child: Text('No transactions found.', style: TextStyle(color: AppTheme.textSecondary))),
            columns: [
              AdaptiveColumn(
                label: 'Date', width: 90 * _fs,
                cell: (e) {
                  final syn = _synthCell(e, 'date'); if (syn != null) return syn;
                  final dt = DateTime.tryParse(e['date'] as String? ?? '');
                  return Text(dt != null ? DateFormat('d MMM yy').format(dt) : '-', style: const TextStyle(fontSize: 12));
                },
              ),
              AdaptiveColumn(
                label: 'Voucher', width: 100 * _fs, isTitle: true,
                cell: (e) => _synthCell(e, 'voucher') ?? MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    onTap: () => _openVoucher(e),
                    child: Text(e['voucher'] as String? ?? '',
                      style: TextStyle(fontSize: 12, color: AppTheme.primary, fontWeight: FontWeight.w700, decoration: TextDecoration.underline),
                      overflow: TextOverflow.ellipsis),
                  ),
                ),
              ),
              AdaptiveColumn(
                label: 'Description', width: null,
                cell: (e) => _synthCell(e, 'desc') ?? (e['_child'] == true ? Padding(padding: const EdgeInsets.only(left: 14), child: _descCell(e)) : _descCell(e)),
              ),
              AdaptiveColumn(
                label: 'Type', width: 80 * _fs,
                cell: (e) {
                  final syn = _synthCell(e, 'type'); if (syn != null) return syn;
                  final type = e['type'] as String;
                  return Align(alignment: Alignment.centerLeft, child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                    decoration: BoxDecoration(color: _typeColor(type).withOpacity(0.1), borderRadius: BorderRadius.circular(4)),
                    child: Text(type, style: TextStyle(fontSize: 9, color: _typeColor(type), fontWeight: FontWeight.w700), overflow: TextOverflow.ellipsis),
                  ));
                },
              ),
              AdaptiveColumn(
                label: 'Debit', width: 110 * _fs, align: TextAlign.right,
                cell: (e) {
                  final syn = _synthCell(e, 'debit'); if (syn != null) return syn;
                  final d = e['debit'] as double;
                  return Text(d > 0 ? 'Rs. ${money(d)}' : '-', textAlign: TextAlign.right,
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: d > 0 ? AppTheme.primary : Colors.black26));
                },
              ),
              AdaptiveColumn(
                label: 'Credit', width: 110 * _fs, align: TextAlign.right,
                cell: (e) {
                  final syn = _synthCell(e, 'credit'); if (syn != null) return syn;
                  final c = e['credit'] as double;
                  return Text(c > 0 ? 'Rs. ${money(c)}' : '-', textAlign: TextAlign.right,
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c > 0 ? Colors.green.shade700 : Colors.black26));
                },
              ),
              AdaptiveColumn(
                label: 'Balance', width: 110 * _fs, align: TextAlign.right, isTrailing: true,
                cell: (e) {
                  final syn = _synthCell(e, 'balance'); if (syn != null) return syn;
                  final b = e['display_balance'] as double;
                  return Text('Rs. ${money(b)}', textAlign: TextAlign.right,
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: b < 0 ? AppTheme.danger : Colors.green.shade700));
                },
              ),
            ],
            footer: display.isEmpty ? null : Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              decoration: BoxDecoration(
                color: AppTheme.background,
                borderRadius: const BorderRadius.vertical(bottom: Radius.circular(10)),
                border: const Border(top: BorderSide(color: AppTheme.border)),
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Row(children: [
                  Expanded(child: Text(_dated ? '${display.length} entries · selected period' : '${display.length} entries',
                      style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
                  if (_dated)
                    Flexible(child: Text('Dr ${money(totalDebit)} · Cr ${money(totalCredit)} · Net ',
                        overflow: TextOverflow.ellipsis, textAlign: TextAlign.right,
                        style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
                  Text('Rs. ${money(netBal)}',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: netBal < 0 ? AppTheme.danger : Colors.green.shade700)),
                ]),
                if (_dated) ...[
                  const SizedBox(height: 6),
                  Row(children: [
                    Expanded(child: Text('From beginning to $_uptoLabel',
                        style: const TextStyle(fontSize: 12, color: AppTheme.textPrimary, fontWeight: FontWeight.w700))),
                    Flexible(child: Text('Dr ${money(allDr)} · Cr ${money(allCr)} · Balance ',
                        overflow: TextOverflow.ellipsis, textAlign: TextAlign.right,
                        style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
                    Text('Rs. ${money(closing)}',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: closing < 0 ? AppTheme.danger : Colors.green.shade700)),
                  ]),
                ],
              ]),
            ),
          ))),
        ]),
      ),
    );
  }

  Color _typeColor(String type) {
    switch (type) {
      case 'Purchase Invoice': return Colors.indigo;
      case 'Purchase Return': return Colors.amber.shade800;
      case 'Receipt (CRV)': return Colors.green;
      case 'Payment (CPV)': return Colors.orange;
      case 'Journal (JV)': return Colors.teal;
      default: return AppTheme.textSecondary;
    }
  }

  Widget _agingButton() => OutlinedButton.icon(
    icon: _agingLoading
      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
      : Icon(Icons.hourglass_bottom_outlined, size: 16, color: Colors.orange.shade800),
    label: Text('Show Aging', style: TextStyle(fontSize: 12, color: Colors.orange.shade800)),
    onPressed: _agingLoading ? null : _showAging,
    style: OutlinedButton.styleFrom(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      side: BorderSide(color: Colors.orange.shade300)),
  );

  /// Aging of what we owe the selected supplier, straight from `rpc_supplier_aging` (and
  /// `rpc_supplier_aging_detail` for the open bills) — the same functions the Supplier Aging
  /// report uses, so the figures can never disagree with it. Fetches BEFORE showing anything,
  /// then opens the dialog on its own navigator (popping the screen's navigator would unwind
  /// the route and leave a white screen).
  bool _agingLoading = false;

  /// The RPC takes an optional branch; org-wide is what the Supplier Aging report uses, so we
  /// pass none. If the server's version doesn't accept the parameter, retry without it.
  Future<List> _agingRpc(SupabaseClient client, String fn, String orgId, String asOf) async {
    try {
      final r = await client.rpc(fn, params: {'p_org_id': orgId, 'p_as_of': asOf, 'p_branch_id': null});
      return (r as List? ?? const []);
    } on PostgrestException catch (e) {
      final msg = e.message.toLowerCase();
      final mismatch = e.code == 'PGRST202' ||
          (msg.contains('function') && (msg.contains('does not exist') || msg.contains('could not find')));
      if (!mismatch) rethrow;
      final r = await client.rpc(fn, params: {'p_org_id': orgId, 'p_as_of': asOf});
      return (r as List? ?? const []);
    }
  }

  Future<void> _showAging() async {
    final sup = _selectedSupplier;
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (sup == null || orgId == null || _agingLoading) return;
    final supId = sup['id'] as String;

    setState(() => _agingLoading = true);

    // Five buckets: cur (0-30), b1 (31-60), b2 (61-90), b3 (91-120), b4 (120+).
    // The RPC returns what we OWE as a positive figure (an advance is negative).
    double cur = 0, b1 = 0, b2 = 0, b3 = 0, b4 = 0, net = 0;
    final items = <Map<String, dynamic>>[];
    String? err;
    try {
      final client = Supabase.instance.client;
      final asOf = DateFormat('yyyy-MM-dd').format(DateTime.now());
      final agg = await _agingRpc(client, 'rpc_supplier_aging', orgId, asOf);
      for (final a in agg) {
        if ((a as Map)['supplier_id'] == supId) {
          cur = (a['cur'] as num?)?.toDouble() ?? 0;
          b1 = (a['b1'] as num?)?.toDouble() ?? 0;
          b2 = (a['b2'] as num?)?.toDouble() ?? 0;
          b3 = (a['b3'] as num?)?.toDouble() ?? 0;
          b4 = (a['b4'] as num?)?.toDouble() ?? 0;
          net = (a['total'] as num?)?.toDouble() ?? 0;
          break;
        }
      }
      // Open bills are best-effort: the buckets are the point.
      try {
        final det = await _agingRpc(client, 'rpc_supplier_aging_detail', orgId, asOf);
        for (final d in det) {
          final m = d as Map;
          if (m['supplier_id'] != supId) continue;
          items.add({
            'voucher': (m['reference_number'] as String?) ?? '-',
            'date': DateTime.tryParse('${m['ref_date']}'),
            'amount': (m['open_amt'] as num?)?.toDouble() ?? 0,
            'age': (m['age_days'] as num?)?.toInt() ?? 0,
          });
        }
        items.sort((a, b) => (b['age'] as int).compareTo(a['age'] as int));
      } catch (_) {}
    } catch (e) {
      err = '$e';
    }

    if (!mounted) return;
    setState(() => _agingLoading = false);

    await showDialog<void>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          Text('Aging — ${sup['name'] ?? ''}',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
          Text('Payable · as of ${DateFormat('d MMM yyyy').format(DateTime.now())}',
              style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary, fontWeight: FontWeight.w400)),
        ]),
        content: SizedBox(
          width: context.isMobile ? double.maxFinite : 520,
          child: err != null
            ? Text('Could not load aging: $err', style: const TextStyle(fontSize: 12, color: AppTheme.danger))
            : SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                LayoutBuilder(builder: (_, c) {
                  final w = c.maxWidth.isFinite ? (c.maxWidth - 10) / 2 : 150.0;
                  return Wrap(spacing: 10, runSpacing: 10, children: [
                    SizedBox(width: w, child: _AgeBucket(label: 'Current (0–30)', value: cur, color: Colors.green.shade700)),
                    SizedBox(width: w, child: _AgeBucket(label: '31–60 days', value: b1, color: Colors.orange)),
                    SizedBox(width: w, child: _AgeBucket(label: '61–90 days', value: b2, color: Colors.deepOrange)),
                    SizedBox(width: w, child: _AgeBucket(label: '91–120 days', value: b3, color: Colors.red.shade600)),
                    SizedBox(width: w, child: _AgeBucket(label: '120+ days', value: b4, color: AppTheme.danger)),
                  ]);
                }),
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(
                    color: AppTheme.background,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: AppTheme.border),
                  ),
                  child: Row(children: [
                    Text(net < -0.5 ? 'Net Advance' : 'Total Payable',
                        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
                    const Spacer(),
                    Text('Rs. ${money(net.abs())}',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800,
                            color: net > 0.5 ? AppTheme.danger : Colors.green.shade700)),
                  ]),
                ),
                if (items.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  const Text('Open bills',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
                  const SizedBox(height: 6),
                  for (final it in items)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Row(children: [
                        SizedBox(width: 104, child: Text(it['voucher'] as String,
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                            overflow: TextOverflow.ellipsis)),
                        Expanded(child: Text(
                            it['date'] == null ? '-' : DateFormat('d MMM yy').format(it['date'] as DateTime),
                            style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary))),
                        Text('${it['age']}d  ',
                            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700,
                                color: (it['age'] as int) > 60 ? AppTheme.danger
                                     : (it['age'] as int) > 30 ? Colors.deepOrange
                                     : AppTheme.textSecondary)),
                        Text('Rs. ${money(it['amount'] as double)}',
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                      ]),
                    ),
                ],
              ])),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogCtx).pop(), child: const Text('Close')),
        ],
      ),
    );
  }

  void _exportCsv() {
    final display = _displayEntries;
    if (display.isEmpty || _selectedSupplier == null) return;
    final buf = StringBuffer();
    String esc(String s) => '"' + s.replaceAll('"', '""') + '"';
    final cust = _selectedSupplier!;
    final custLabel = '${cust['name']}${cust['code'] != null ? ' (${cust['code']})' : ''}';
    buf.writeln('Supplier Ledger');
    buf.writeln('Supplier,' + esc(custLabel));
    buf.writeln('Branch,' + esc('All Branches'));
    if (_dateFrom != null) buf.writeln('From,' + DateFormat('yyyy-MM-dd').format(_dateFrom!));
    if (_dateTo != null) buf.writeln('To,' + DateFormat('yyyy-MM-dd').format(_dateTo!));
    buf.writeln('Generated,' + DateFormat('yyyy-MM-dd HH:mm').format(DateTime.now()));
    buf.writeln('');
    buf.writeln('Date,Voucher,Description,Type,Debit,Credit,Balance');
    double td = 0, tc = 0;
    for (final e in _grouped(display)) {
      if (e['_kind'] == 'sub') {
        // Vendor-invoice subtotal (informational: not added to the totals).
        buf.writeln(['', '', esc('Vendor Inv #${e['ven']} total'), esc('Subtotal'), (e['debit'] as double).toStringAsFixed(2), (e['credit'] as double).toStringAsFixed(2), ''].join(','));
        continue;
      }
      final ds = e['date'] as String? ?? '';
      final dt = DateTime.tryParse(ds); final date = dt != null ? DateFormat('yyyy-MM-dd').format(dt) : '';
      td += e['debit'] as double; tc += e['credit'] as double;
      buf.writeln([date, esc(e['voucher'] as String? ?? ''), esc(_exportDesc(e)), esc(e['type'] as String), (e['debit'] as double).toStringAsFixed(2), (e['credit'] as double).toStringAsFixed(2), (e['display_balance'] as double).toStringAsFixed(2)].join(','));
    }
    buf.writeln(',,,${_dated ? 'Total (selected period)' : 'Total'},' + td.toStringAsFixed(2) + ',' + tc.toStringAsFixed(2) + ',' + (td - tc).toStringAsFixed(2));
    if (_dated) {
      final (aDr, aCr) = _uptoTotals;
      if (_dateFrom != null) buf.writeln(',,,Opening (before $_fromLabel),,,' + _openingBal.toStringAsFixed(2));
      buf.writeln(',,,Total from beginning to $_uptoLabel,' + aDr.toStringAsFixed(2) + ',' + aCr.toStringAsFixed(2) + ',' + (aDr - aCr).toStringAsFixed(2));
    }
    final csvContent = String.fromCharCode(0xFEFF) + buf.toString();
    final blob = html.Blob([csvContent], 'text/csv;charset=utf-8');
    final url = html.Url.createObjectUrlFromBlob(blob);
    final safeName = (cust['name'] as String).replaceAll(RegExp(r'[^A-Za-z0-9]+'), '_');
    final filename = 'ledger_' + safeName + '_' + DateFormat('yyyyMMdd').format(DateTime.now()) + '.csv';
    final anchor = html.AnchorElement(href: url)..download = filename..style.display = 'none';
    html.document.body!.append(anchor);
    anchor.click();
    Future.delayed(const Duration(seconds: 5), () { anchor.remove(); html.Url.revokeObjectUrl(url); });
  }

  // Purchase-return line items live in a child table whose name / foreign-key
  // column varies by schema generation. The old code hard-coded
  // `purchase_return_invoice_items.invoice_id`, which resolved to nothing on
  // this org (header loaded fine, but the modal showed "No lines"). Mirror the
  // defensive resolution used for the return *header*: probe candidate child
  // tables, discover which FK column they actually expose by sampling one row,
  // then query by the header id. First non-empty result wins.
  Future<List<dynamic>> _loadReturnLines(SupabaseClient client, String returnId) async {
    const tables = [
      'purchase_return_invoice_items',
      'purchase_return_items',
      'purchase_return_lines',
      'pri_items',
      'pri_lines',
    ];
    const fkCandidates = [
      'invoice_id',
      'return_invoice_id',
      'purchase_return_invoice_id',
      'purchase_return_id',
      'return_id',
      'pri_id',
      'header_id',
      'parent_id',
    ];
    for (final tbl in tables) {
      Map<String, dynamic>? sample;
      try {
        final probe = await client.from(tbl).select('*').limit(1);
        if (probe is List && probe.isNotEmpty) {
          sample = Map<String, dynamic>.from(probe.first as Map);
        } else {
          // Table exists but is globally empty — nothing to key on; skip it.
          continue;
        }
      } catch (_) {
        // Table doesn't exist in this schema — try the next candidate.
        continue;
      }
      final fks = fkCandidates.where(sample.containsKey).toList();
      final hasProduct = sample.containsKey('product_id');
      for (final fk in fks) {
        try {
          final sel = hasProduct ? '*, products(name, sku)' : '*';
          final rows = await client.from(tbl).select(sel).eq(fk, returnId);
          if (rows is List && rows.isNotEmpty) return rows;
        } catch (_) {
          // The products() embed may not be declared as a relationship on this
          // table; retry the same key without the join before giving up.
          try {
            final rows = await client.from(tbl).select('*').eq(fk, returnId);
            if (rows is List && rows.isNotEmpty) return rows;
          } catch (_) {}
        }
      }
    }
    return const [];
  }

  Future<void> _openVoucher(Map<String, dynamic> entry) async {
    final id = entry['id'] as String?;
    final type = entry['type'] as String;
    if (id == null || id.isEmpty) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('No voucher ID to open')));
      return;
    }
    if (type == 'Journal (JV)' || type == 'Opening Balance' || type == 'Job-work Fee') {
      await showJournalModal(context, entryId: id); // opens in place (also in the installed app)
      return;
    }
    Map<String, dynamic>? voucher;
    List<dynamic> lines = [];
    String? err;
    // A dropped connection ("Failed to fetch") is retried once before giving up.
    for (var attempt = 0; attempt < 2; attempt++) {
    err = null;
    try {
      final client = Supabase.instance.client;
      switch (type) {
        case 'Purchase Invoice':
          voucher = await client.from('purchase_invoices').select('*, suppliers(name)').eq('id', id).maybeSingle();
          if (voucher != null) lines = await client.from('purchase_invoice_items').select('*, products(name, sku)').eq('invoice_id', id);
          break;
        case 'Purchase Return':
          voucher = await client.from('purchase_return_invoices').select('*, suppliers(name)').eq('id', id).maybeSingle();
          if (voucher != null) lines = await _loadReturnLines(client, id);
          break;
        case 'Receipt (CRV)':
          voucher = await client.from('crv_vouchers').select('*').eq('id', id).maybeSingle();
          if (voucher != null) lines = await client.from('crv_voucher_lines').select('*').eq('voucher_id', id);
          break;
        case 'Payment (CPV)':
          voucher = await client.from('cpv_vouchers').select('*').eq('id', id).maybeSingle();
          if (voucher != null) lines = await client.from('cpv_voucher_lines').select('*').eq('voucher_id', id);
          break;
      }
    } catch (e) { err = e.toString(); }
    final network = err != null && (err.contains('Failed to fetch') || err.contains('ClientException') || err.contains('SocketException'));
    if (!network) break;
    await Future.delayed(const Duration(milliseconds: 800));
    }
    if (!mounted) return;
    final v = voucher;
    if (v == null) {
      final network = err != null && (err.contains('Failed to fetch') || err.contains('ClientException'));
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(network
          ? 'Could not open the voucher — the connection dropped. Please tap it again.'
          : (err == null ? 'This voucher was not found.' : 'Could not open the voucher.'))));
      return;
    }
    // Related-document cross-refs + creator name.
    final refs = <String, String>{};
    String? creator;
    try {
      final client = Supabase.instance.client;
      final cb = v['created_by'] as String?;
      if (cb != null && cb.isNotEmpty) {
        final u = await client.from('users').select('name').eq('id', cb).maybeSingle();
        creator = u?['name'] as String?;
      }
      if (type == 'Purchase Invoice') {
        final poId = v['po_id'] as String?;
        if (poId != null && poId.isNotEmpty) {
          final r = await client.from('purchase_orders').select('voucher_number').eq('id', poId).maybeSingle();
          final n = r?['voucher_number'] as String?;
          if (n != null && n.isNotEmpty) refs['PO'] = n;
        }
        final grnId = v['grn_id'] as String?;
        if (grnId != null && grnId.isNotEmpty) {
          final r = await client.from('purchase_grns').select('voucher_number').eq('id', grnId).maybeSingle();
          final n = r?['voucher_number'] as String?;
          if (n != null && n.isNotEmpty) refs['GRN'] = n;
        }
      }
    } catch (_) {}
    if (!mounted) return;
    await showDialog(context: context, builder: (ctx) => _buildVoucherDialog(ctx, type, v, lines, refs, creator));
  }

  Widget _metaChip(IconData icon, String text) => Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 13, color: AppTheme.textSecondary),
        const SizedBox(width: 5),
        Text(text, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
      ]);

  Widget _buildVoucherDialog(BuildContext ctx, String type, Map<String, dynamic> v, List<dynamic> lines, Map<String, String> refs, String? creator) {
    final isPR = type == 'Receipt (CRV)' || type == 'Payment (CPV)';
    final vNum = ((v['voucher_number'] ?? v['invoice_number'] ?? v['transaction_number'] ?? '') as String);
    final dateStr = ((v['voucher_date'] ?? v['invoice_date'] ?? v['transacted_at'] ?? v['created_at'] ?? '') as String);
    final dt = DateTime.tryParse(dateStr);
    final dateFmt = dt != null ? DateFormat('d MMM yyyy').format(dt) : '-';
    final cust = v['suppliers'];
    final supplierName = (cust is Map ? cust['name'] as String? : null) ?? '';
    final supplierCode = (cust is Map ? cust['code'] as String? : null) ?? '';
    double total = 0;
    if (isPR) {
      for (final ln in lines) { total += ((ln['amount']) as num?)?.toDouble() ?? 0; }
    } else {
      total = ((v['grand_total'] ?? v['total'] ?? v['total_amount'] ?? v['net_amount']) as num?)?.toDouble() ?? 0;
    }
    return Dialog(
      // On a phone the voucher takes nearly the full width: the line tables need it.
      insetPadding: EdgeInsets.symmetric(horizontal: context.isMobile ? 10 : 40, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 800, maxHeight: 700),
        child: Padding(
          padding: EdgeInsets.all(context.isMobile ? 12 : 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                Text(type, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                Row(mainAxisSize: MainAxisSize.min, children: [
                  LedgerVoucherPrintButton(type: type, id: v['id'] as String?, orgId: _orgId, orgName: ref.read(currentUserProvider)?.orgName ?? 'Opstation'),
                  const SizedBox(width: 6),
                  IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.of(ctx, rootNavigator: true).pop()),
                ]),
              ]),
              const SizedBox(height: 4),
              Text(vNum, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: AppTheme.primary)),
              const SizedBox(height: 8),
              Wrap(spacing: 18, runSpacing: 6, children: [
                Row(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.calendar_today, size: 13, color: AppTheme.textSecondary),
                  const SizedBox(width: 5),
                  Text(dateFmt, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                ]),
                if (supplierName.isNotEmpty) Row(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.person, size: 13, color: AppTheme.textSecondary),
                  const SizedBox(width: 5),
                  Text(supplierName + (supplierCode.isNotEmpty ? ' (' + supplierCode + ')' : ''), style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                ]),
                if (v['status'] != null) Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(color: const Color(0xFFE3F2FD), borderRadius: BorderRadius.circular(10)),
                  child: Text((v['status'] as String).toUpperCase(), style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: AppTheme.primary)),
                ),
                for (final e in refs.entries) _metaChip(Icons.link, e.key + ': ' + e.value),
                if (creator != null && creator.isNotEmpty) _metaChip(Icons.badge_outlined, 'By ' + creator),
              ]),
              const SizedBox(height: 14),
              const Divider(height: 1),
              const SizedBox(height: 8),
              Flexible(child: SingleChildScrollView(child: isPR ? _prLines(lines) : _prodLines(lines))),
              const SizedBox(height: 8),
              const Divider(height: 1),
              const SizedBox(height: 8),
              Builder(builder: (_) {
                double subtotal = 0;
                if (!isPR) {
                  for (final ln in lines) {
                    final q = ((ln['qty'] ?? ln['quantity'] ?? ln['qty_delivered'] ?? ln['qty_received']) as num?)?.toDouble() ?? 0;
                    final p = ((ln['unit_price'] ?? ln['price'] ?? ln['unit_cost']) as num?)?.toDouble() ?? 0;
                    subtotal += q * p;
                  }
                }
                final discount = subtotal - total;
                final showBreakdown = !isPR && discount > 0.01;
                const lbl = TextStyle(fontSize: 13, color: AppTheme.textSecondary);
                Widget ln(String l, String val, {bool strong = false}) => Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                        Text(l, style: strong ? const TextStyle(fontSize: 15, fontWeight: FontWeight.w600) : lbl),
                        const SizedBox(width: 8),
                        Text('Rs. ' + val, style: strong
                            ? const TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: AppTheme.primary)
                            : lbl),
                      ]),
                    );
                return Column(crossAxisAlignment: CrossAxisAlignment.end, mainAxisSize: MainAxisSize.min, children: [
                  if (showBreakdown) ln('Subtotal:', money(subtotal)),
                  if (showBreakdown) ln('Discount:', '-' + money(discount)),
                  ln('Total:', money(total), strong: true),
                ]);
              }),
            ],
          ),
        ),
      ),
    );
  }

  Widget _prLines(List<dynamic> lines) {
    if (lines.isEmpty) return const Padding(padding: EdgeInsets.all(24), child: Center(child: Text('No lines', style: TextStyle(color: AppTheme.textSecondary))));
    return Column(children: [
      Container(color: const Color(0xFFF5F5F5), padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8), child: Row(children: const [
        Expanded(flex: 3, child: Text('Account / Party', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12))),
        Expanded(flex: 3, child: Text('Description', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12))),
        Expanded(flex: 2, child: Text('Amount', textAlign: TextAlign.right, style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12))),
      ])),
      ...lines.map((line) {
        final amount = ((line['amount']) as num?)?.toDouble() ?? 0;
        return Container(
          decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: Color(0xFFEEEEEE)))),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          child: Row(children: [
            Expanded(flex: 3, child: Text((line['account_name'] as String?) ?? '', style: const TextStyle(fontSize: 12))),
            Expanded(flex: 3, child: Text((line['description'] as String?) ?? '', style: const TextStyle(fontSize: 12))),
            Expanded(flex: 2, child: Text('Rs. ' + money(amount), textAlign: TextAlign.right, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600))),
          ]),
        );
      }),
    ]);
  }

  Widget _prodLines(List<dynamic> lines) {
    if (lines.isEmpty) return const Padding(padding: EdgeInsets.all(24), child: Center(child: Text('No lines', style: TextStyle(color: AppTheme.textSecondary))));
    return Column(children: [
      Container(color: const Color(0xFFF5F5F5), padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8), child: Row(children: const [
        Expanded(flex: 4, child: Text('Product', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12))),
        Expanded(flex: 1, child: Text('Qty', textAlign: TextAlign.right, style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12))),
        Expanded(flex: 2, child: Text('Price', textAlign: TextAlign.right, style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12))),
        Expanded(flex: 2, child: Text('Disc', textAlign: TextAlign.right, style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12))),
        Expanded(flex: 2, child: Text('Total', textAlign: TextAlign.right, style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12))),
      ])),
      ...lines.map((line) {
        final qty = ((line['qty'] ?? line['quantity'] ?? line['qty_delivered'] ?? line['qty_received']) as num?)?.toDouble() ?? 0;
        final price = ((line['unit_price'] ?? line['price'] ?? line['unit_cost']) as num?)?.toDouble() ?? 0;
        final gross = qty * price;
        final storedTotal = (line['line_total'] ?? line['total'] ?? line['amount']) as num?;
        double lineTotal;
        if (storedTotal != null) {
          lineTotal = storedTotal.toDouble();
        } else {
          final dt = line['discount_type'] as String?;
          final draw = ((line['discount']) as num?)?.toDouble() ?? 0;
          lineTotal = gross - (dt == 'percent' ? gross * draw / 100 : draw);
        }
        final lineDisc = gross - lineTotal;
        final prod = line['products'];
        final prodName = (prod is Map ? prod['name'] as String? : null) ?? (line['product_name'] as String?) ?? (line['description'] as String?) ?? '';
        return Container(
          decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: Color(0xFFEEEEEE)))),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          child: Row(children: [
            Expanded(flex: 4, child: Text(prodName, style: const TextStyle(fontSize: 12))),
            Expanded(flex: 1, child: Text(qty % 1 == 0 ? qty.toInt().toString() : qty.toString(), textAlign: TextAlign.right, style: const TextStyle(fontSize: 12))),
            Expanded(flex: 2, child: Text('Rs. ' + price.toStringAsFixed(2), textAlign: TextAlign.right, style: const TextStyle(fontSize: 12))),
            Expanded(flex: 2, child: Text(lineDisc.abs() < 0.01 ? '—' : 'Rs. ' + money(lineDisc), textAlign: TextAlign.right, style: TextStyle(fontSize: 12, color: lineDisc.abs() < 0.01 ? AppTheme.textSecondary : AppTheme.danger))),
            Expanded(flex: 2, child: Text('Rs. ' + money(lineTotal), textAlign: TextAlign.right, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600))),
          ]),
        );
      }),
    ]);
  }

  // Build the ledger as a real PDF and open the device's native share sheet
  // (WhatsApp, email, files…) — the shared item is the PDF file itself.
  /// Single source of truth for the ledger document. Both the Share button and
  /// the Print / Save-as-PDF button build from this, so the PDF a party receives
  /// via WhatsApp is byte-for-byte identical to the printed / saved one.
  LedgerDoc? _buildLedgerDoc() {
    final display = _displayEntries;
    if (display.isEmpty || _selectedSupplier == null) return null;
    double td = 0, tc = 0;
    for (final e in display) { td += e['debit'] as double; tc += e['credit'] as double; }
    final (aDr, aCr) = _uptoTotals;
    final closingDoc = aDr - aCr;
    final netBal = td - tc; // payable negative, advance positive
    final sup = _selectedSupplier!;
    final supplierName = (sup['name'] as String?) ?? '';
    final supplierCode = (sup['code'] as String?) ?? '';
    final genTime = DateFormat(orgTime('d MMM yyyy, h:mm a')).format(DateTime.now());
    final period = (_dateFrom != null || _dateTo != null)
      ? (_dateFrom != null ? DateFormat('d MMM yy').format(_dateFrom!) : 'Beginning') + ' to ' + (_dateTo != null ? DateFormat('d MMM yy').format(_dateTo!) : 'Today')
      : '';
    final lines = <LedgerLine>[];
    for (final e in _grouped(display)) {
      if (e['_kind'] == 'sub') {
        final sd = e['debit'] as double, sc = e['credit'] as double;
        lines.add(LedgerLine('', '', 'Vendor Inv #${e['ven']} total', 'Subtotal',
            sd > 0 ? money(sd) : '-', sc > 0 ? money(sc) : '-', ''));
        continue;
      }
      final dt = DateTime.tryParse(e['date'] as String? ?? '');
      final date = dt != null ? DateFormat('d MMM yy').format(dt) : '-';
      final debit = e['debit'] as double; final credit = e['credit'] as double;
      lines.add(LedgerLine(date, e['voucher'] as String? ?? '', _pdfDetail(e) == null ? _exportDesc(e) : ((e['description'] as String?) ?? ''), e['type'] as String? ?? '',
        debit > 0 ? money(debit) : '-', credit > 0 ? money(credit) : '-', money(e['display_balance'] as double),
        items: _pdfDetail(e)?.items ?? const [], extras: _pdfDetail(e)?.extras ?? ''));
    }
    final fileBase = (supplierName + '_' + DateFormat('d MMM yyyy').format(DateTime.now()) + '_Ledger')
        .replaceAll(RegExp(r'[^A-Za-z0-9 _,\-\.]'), '').trim();
    return LedgerDoc(
      docTitle: 'Supplier Ledger', orgName: _showOrgName ? (ref.read(currentUserProvider)?.orgName ?? 'Opstation') : '',
      partyName: supplierName, partyCode: supplierCode, branchName: 'All Branches',
      period: period, genTime: genTime, lines: lines,
      totalDebit: money(td), totalCredit: money(tc),
      openingLabel: _dateFrom != null ? 'Opening balance (before $_fromLabel)' : null,
      openingBalance: _dateFrom != null ? money(_openingBal) : null,
      overallLabel: _dated ? 'Total from beginning to $_uptoLabel' : null,
      overallDebit: _dated ? money(aDr) : null,
      overallCredit: _dated ? money(aCr) : null,
      overallBalance: _dated ? money(closingDoc) : null,
      netBalanceLabel: _dated
          ? (closingDoc < 0 ? 'Net Payable as of $_uptoLabel: Rs. ' : 'Net Advance as of $_uptoLabel: Rs. ') + money(closingDoc.abs())
          : (netBal < 0 ? 'Net Payable: Rs. ' : 'Net Advance: Rs. ') + money(netBal.abs()),
      netBalanceValue: 'Rs. ' + money(_dated ? closingDoc : netBal),
      netIsDanger: (_dated ? closingDoc : netBal) < 0, fileBase: fileBase,
      footerMessage: _footerMsg,
    );
  }

  Future<void> _shareLedger() async {
    try {
      final d = _buildLedgerDoc();
      if (d == null) return;
      // A long Detailed ledger takes a few seconds to lay out: show progress
      // and let it paint before the work starts.
      SavingOverlay.show(context, label: 'Preparing PDF…');
      await Future.delayed(const Duration(milliseconds: 60));
      try {
        await shareLedgerPdf(d);
      } finally {
        SavingOverlay.hide();
      }
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Share failed: $e')));
    }
  }

  Future<void> _printLedger() async {
    try {
      final d = _buildLedgerDoc();
      if (d == null) return;
      // A long Detailed ledger takes a few seconds to lay out: show progress
      // and let it paint before the work starts.
      SavingOverlay.show(context, label: 'Preparing PDF…');
      await Future.delayed(const Duration(milliseconds: 60));
      try {
        await printLedgerPdf(d);
      } finally {
        SavingOverlay.hide();
      }
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Print error: ' + e.toString())));
    }
  }

}

class _Stat extends StatelessWidget {
  final String label, value; final Color color;
  const _Stat({required this.label, required this.value, required this.color});
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
    decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(label, style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
      Text(value, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: color)),
    ]),
  );
}

/// One aging bucket in the Show Aging dialog (same look as the customer ledger's).
class _AgeBucket extends StatelessWidget {
  final String label;
  final double value;
  final Color color;
  const _AgeBucket({required this.label, required this.value, required this.color});

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
    decoration: BoxDecoration(
      color: color.withOpacity(0.07),
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: color.withOpacity(0.25)),
    ),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(label, style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary),
          maxLines: 1, overflow: TextOverflow.ellipsis),
      const SizedBox(height: 2),
      Text('Rs. ${value.toStringAsFixed(0)}',
          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: color),
          maxLines: 1, overflow: TextOverflow.ellipsis),
    ]),
  );
}

/// Large supplier search window: type a name or code, arrow keys + Enter or a click to choose.
class _SupplierPickerDialog extends StatefulWidget {
  final List<Map<String, dynamic>> suppliers;
  final String? selectedId;
  const _SupplierPickerDialog({required this.suppliers, required this.selectedId});
  @override
  State<_SupplierPickerDialog> createState() => _SupplierPickerDialogState();
}

class _SupplierPickerDialogState extends State<_SupplierPickerDialog> {
  static const _rowH = 54.0;
  static const _limit = 100;
  final _ctl = TextEditingController();
  final _scroll = ScrollController();
  List<Map<String, dynamic>> _shown = [];
  int _hi = 0;
  int _matches = 0;

  @override
  void initState() {
    super.initState();
    _filter('');
  }

  @override
  void dispose() { _ctl.dispose(); _scroll.dispose(); super.dispose(); }

  void _filter(String q) {
    final query = q.toLowerCase().trim();
    final all = query.isEmpty
        ? widget.suppliers
        : widget.suppliers.where((c) => matchesQuery('${c['name'] ?? ''} ${c['code'] ?? ''}', query)).toList();
    setState(() {
      _matches = all.length;
      _shown = all.take(_limit).toList();
      _hi = 0;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _move(int d) {
    if (_shown.isEmpty) return;
    setState(() => _hi = (_hi + d).clamp(0, _shown.length - 1));
    final top = _hi * _rowH;
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    if (top < pos.pixels) {
      _scroll.jumpTo(top);
    } else if (top + _rowH > pos.pixels + pos.viewportDimension) {
      _scroll.jumpTo(top + _rowH - pos.viewportDimension);
    }
  }

  void _choose(Map<String, dynamic> c) => Navigator.pop(context, c);

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 720, maxHeight: size.height * 0.85),
        child: SizedBox(
          width: size.width < 760 ? double.infinity : 720,
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                const Icon(Icons.local_shipping_outlined, size: 22, color: AppTheme.primary),
                const SizedBox(width: 10),
                const Expanded(child: Text('Select supplier', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800))),
                IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(context)),
              ]),
              const SizedBox(height: 8),
              Focus(
                onKeyEvent: (_, event) {
                  if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
                  if (event.logicalKey == LogicalKeyboardKey.arrowDown) { _move(1); return KeyEventResult.handled; }
                  if (event.logicalKey == LogicalKeyboardKey.arrowUp) { _move(-1); return KeyEventResult.handled; }
                  if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.enter && _shown.isNotEmpty) { _choose(_shown[_hi]); return KeyEventResult.handled; }
                  return KeyEventResult.ignored;
                },
                child: TextField(
                  controller: _ctl,
                  autofocus: true,
                  onChanged: _filter,
                  decoration: InputDecoration(
                    hintText: 'Type a name or code',
                    prefixIcon: const Icon(Icons.search, size: 20),
                    border: const OutlineInputBorder(),
                    isDense: true,
                    suffixIcon: _ctl.text.isEmpty ? null : IconButton(icon: const Icon(Icons.close, size: 16), onPressed: () { _ctl.clear(); _filter(''); }),
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                _matches == 0 ? 'No supplier found' : (_matches > _limit ? 'Showing the first $_limit of $_matches. Type more to narrow it.' : '$_matches supplier${_matches == 1 ? '' : 's'}'),
                style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary),
              ),
              const SizedBox(height: 6),
              Flexible(
                child: Container(
                  decoration: BoxDecoration(border: Border.all(color: AppTheme.border), borderRadius: BorderRadius.circular(8)),
                  child: _shown.isEmpty
                      ? const SizedBox(height: 120, child: Center(child: Text('No match', style: TextStyle(color: AppTheme.textSecondary))))
                      : ListView.builder(
                          controller: _scroll,
                          shrinkWrap: true,
                          itemExtent: _rowH,
                          itemCount: _shown.length,
                          itemBuilder: (_, i) {
                            final c = _shown[i];
                            final hi = i == _hi;
                            final sel = c['id'] == widget.selectedId;
                            return InkWell(
                              onTap: () => _choose(c),
                              child: Container(
                                color: hi ? AppTheme.primary.withOpacity(0.08) : null,
                                padding: const EdgeInsets.symmetric(horizontal: 14),
                                child: Row(children: [
                                  Expanded(child: Text(c['name'] as String? ?? '', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14, fontWeight: sel ? FontWeight.w800 : FontWeight.w500))),
                                  if (sel) const Padding(padding: EdgeInsets.only(right: 8), child: Icon(Icons.check, size: 16, color: AppTheme.primary)),
                                  if (c['source'] == 'pos') Container(
                                    margin: const EdgeInsets.only(right: 6),
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(color: Colors.purple.withOpacity(0.1), borderRadius: BorderRadius.circular(4)),
                                    child: const Text('POS', style: TextStyle(fontSize: 10, color: Colors.purple, fontWeight: FontWeight.w700)),
                                  ),
                                  if (c['code'] != null) Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                    decoration: BoxDecoration(color: AppTheme.primary.withOpacity(0.08), borderRadius: BorderRadius.circular(4)),
                                    child: Text('${c['code']}', style: TextStyle(fontSize: 11, color: AppTheme.primary, fontWeight: FontWeight.w700)),
                                  ),
                                ]),
                              ),
                            );
                          },
                        ),
                ),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}
