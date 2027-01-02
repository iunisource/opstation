// ignore_for_file: avoid_web_libraries_in_flutter
import '../../../core/widgets/journal_modal.dart';
import '../../../core/utils/void_filter.dart';
import 'dart:html' as html;
import 'dart:js_util' as js_util;
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:intl/intl.dart';
import '../../../core/format/money.dart';
import '../../../core/pdf/ledger_pdf.dart';
import '../../../core/widgets/saving_overlay.dart';
import '../services/ledger_particulars.dart';
import '../../../core/search/text_search.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/adaptive_table.dart';
import '../../../core/widgets/adaptive_master_detail.dart';
import '../../../core/layout/main_layout.dart';
import '../../auth/auth_controller.dart';
import '../../../core/permissions/access_control.dart';
import '../widgets/price_check_dialog.dart';
import '../widgets/ledger_voucher_print_button.dart';
import '../../../core/widgets/ledger_font_control.dart';
import '../../../core/ledger_offline_save.dart';
import '../../../core/format/time_format.dart';

class ErpCustomerLedgerScreen extends ConsumerStatefulWidget {
  /// Account to open (global search / deep link) — wins over the last-viewed one.
  final String? focusId;
  const ErpCustomerLedgerScreen({super.key, this.focusId});
  @override
  ConsumerState<ErpCustomerLedgerScreen> createState() => _ErpCustomerLedgerScreenState();
}

class _ErpCustomerLedgerScreenState extends ConsumerState<ErpCustomerLedgerScreen> {
  /// The account to open: the route's focus (always current), else ?focus= in the URL.
  String? _urlFocus(String href, int qIdx) =>
      (widget.focusId != null && widget.focusId!.isNotEmpty)
          ? widget.focusId
          : (qIdx == -1 ? null : Uri.splitQueryString(href.substring(qIdx + 1))['focus']);

  List<Map<String, dynamic>> _customers = [];
  Map<String, dynamic>? _selectedCustomer;
  List<Map<String, dynamic>> _filteredCustomers = [];
  bool _loadingCustomers = true;
  bool _showDropdown = false;
  int _highlightIndex = -1;
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();

  List<Map<String, dynamic>> _entries = [];
  List<Map<String, dynamic>> _pendingCheques = [];
  List<Map<String, dynamic>> _samples = []; // samples issued to this customer (SQL 562) — memo only
  List<String> _errors = [];
  bool _loading = false;

  DateTime? _dateFrom;
  bool _mobileTools = false; // phone: filters & actions folded away by default
  DateTime? _dateTo;
  String _typeFilter = 'All';

  // Basic / Detailed view. Detailed shows each voucher's particulars (products,
  // rates, payment mode, cheque, other side of a journal…) under the description.
  bool _detailed = false;
  Map<String, LedgerDetail> _particulars = {};
  bool _partLoading = false;
  int _partSeq = 0;
  final _entrySearchCtrl = TextEditingController();

  static const _types = ['All', 'Sales Invoice', 'Sale Return', 'POS Sale', 'POS Payment', 'POS Return', 'POS Refund (Cash)', 'Receipt (CRV)', 'Payment (CPV)', 'Journal (JV)'];

  // Opened from the Customer Balance Report (?from=cbr): show a way back to it.
  bool _fromCbr = false;

  double _fs = 1.0; // ledger text size, this user only
  bool _fullScroll = false; // true = the whole page scrolls (this user only)

  @override
  void initState() {
    super.initState();
    _fs = LedgerFont.load(ref.read(currentUserProvider)?.id);
    _fullScroll = LedgerFont.loadFullScroll(ref.read(currentUserProvider)?.id);
    try { _detailed = html.window.localStorage['cust_ledger_view'] == 'detailed'; } catch (_) {}
    try {
      final href = html.window.location.href;
      final qIdx = href.indexOf('?');
      _fromCbr = qIdx != -1 && Uri.splitQueryString(href.substring(qIdx + 1))['from'] == 'cbr';
    } catch (_) {}
    _earlyRestore();
    _loadCustomers();
    _loadFooterMsg();
    _searchCtrl.addListener(_onSearchChanged);
    _entrySearchCtrl.addListener(() => setState(() {}));
    _searchFocus.addListener(() { if (_searchFocus.hasFocus) setState(() { _showDropdown = true; if (_searchCtrl.text.isEmpty) _filteredCustomers = _customers; }); });
  }

  @override
  void dispose() { _searchCtrl.dispose(); _searchFocus.dispose(); _entrySearchCtrl.dispose(); super.dispose(); }

  void _onSearchChanged() {
    final q = _searchCtrl.text.toLowerCase();
    setState(() {
      _highlightIndex = -1;
      _showDropdown = true;
      _filteredCustomers = _customers.where((c) =>
          matchesQuery('${c['shop_name'] ?? ''} ${c['code'] ?? ''}', q)).toList();
    });
  }

  // Once any account is selected (early restore or by the user) the
  // post-list restore must not override it.
  bool _restored = false;
  int _ledgerSeq = 0;

  /// Opens the target account IMMEDIATELY on open / refresh: the deep-link
  /// (?focus=<id>) or the last-viewed account is fetched on its own (one row)
  /// instead of waiting for the full customer list to page in.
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
        final cid = s['ledger_customer_id'];
        if (cid == null || cid.isEmpty) return;
        id = cid; fromStorage = true;
      }
      final row = await Supabase.instance.client.from('customers')
          .select('id, shop_name, code, source').eq('org_id', orgId).eq('id', id).maybeSingle();
      if (row == null || !mounted || _restored) return;
      if (fromStorage) {
        final dfStr = s['ledger_date_from'];
        final dtStr = s['ledger_date_to'];
        if (dfStr != null && dfStr.isNotEmpty) _dateFrom = DateTime.tryParse(dfStr);
        if (dtStr != null && dtStr.isNotEmpty) _dateTo = DateTime.tryParse(dtStr);
        final tf = s['ledger_type_filter'];
        if (tf != null && _types.contains(tf)) _typeFilter = tf;
      }
      _selectCustomer(Map<String, dynamic>.from(row));
    } catch (_) {/* fall back to the restore after the list loads */}
  }

  void _selectCustomer(Map<String, dynamic> c) {
    _restored = true;
    setState(() {
      _selectedCustomer = c; _entries = []; _pendingCheques = []; _samples = []; _showDropdown = false; _highlightIndex = -1;
      _searchCtrl.text = '${c['shop_name']}${c['code'] != null ? ' (${c['code']})' : ''}';
    });
    _persist();
    _loadLedger(c['id'] as String);
    _loadPendingCheques(c['id'] as String);
    _loadSamples(c['id'] as String);
  }

  String? get _orgId => ref.read(currentUserProvider)?.orgId;

  // Custom ledger footer message + company-name toggle (ERP admin settings).
  String _footerMsg = '';
  bool _showOrgName = true; // org.ledger_show_name_customer (default show)
  Future<void> _loadFooterMsg() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final rows = await Supabase.instance.client.from('app_config').select('key, value')
          .eq('org_id', orgId).inFilter('key', ['org.ledger_msg_customer_enabled', 'org.ledger_msg_customer_text', 'org.ledger_show_name_customer']);
      final cfg = <String, String>{}; for (final r in rows as List) { cfg[r['key'] as String] = r['value'] as String? ?? ''; }
      final on = (cfg['org.ledger_msg_customer_enabled'] ?? 'false') == 'true';
      if (mounted) {
        setState(() {
        _footerMsg = on ? (cfg['org.ledger_msg_customer_text'] ?? '') : '';
        _showOrgName = (cfg['org.ledger_show_name_customer'] ?? 'true') != 'false';
      });
      }
    } catch (_) {}
  }
  String? get _branchId => ref.read(selectedBranchProvider)?['id'] as String?;

  Future<void> _loadCustomers() async {
    final orgId = _orgId; if (orgId == null) { setState(() => _loadingCustomers = false); return; }
    try {
      final List<Map<String, dynamic>> all = [];
      int from = 0; const pageSize = 1000;
      while (true) {
        final page = await Supabase.instance.client.from('customers')
            .select('id, shop_name, code, source').eq('org_id', orgId)
            .order('shop_name').range(from, from + pageSize - 1);
        final list = List<Map<String, dynamic>>.from(page);
        all.addAll(list);
        if (list.length < pageSize) break;
        from += pageSize;
        if (from > 100000) break;
      }
      if (mounted) setState(() { _customers = all; _filteredCustomers = _customers; _loadingCustomers = false; });
      _restoreState();
    } catch (e) {
      if (mounted) setState(() => _loadingCustomers = false);
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Customers load error: $e'), behavior: SnackBarBehavior.floating));
    }
  }

  void _restoreState() {
    if (_restored) return; // already opened by _earlyRestore
    try {
      // Global-search deep link: /erp/customer-ledger?focus=<customer_id>
      // takes priority over the saved (localStorage) selection.
      final href = html.window.location.href;
      final qIdx = href.indexOf('?');
      {
        final focusId = _urlFocus(href, qIdx);
        if (focusId != null && focusId.isNotEmpty) {
          final fm = _customers.where((c) => c['id'] == focusId).toList();
          if (fm.isNotEmpty) { _selectCustomer(fm.first); return; }
        }
      }
      final s = html.window.localStorage;
      final cid = s['ledger_customer_id'];
      if (cid == null || cid.isEmpty) return;
      final m = _customers.where((c) => c['id'] == cid).toList();
      if (m.isEmpty) return;
      final dfStr = s['ledger_date_from'];
      final dtStr = s['ledger_date_to'];
      if (dfStr != null && dfStr.isNotEmpty) _dateFrom = DateTime.tryParse(dfStr);
      if (dtStr != null && dtStr.isNotEmpty) _dateTo = DateTime.tryParse(dtStr);
      final tf = s['ledger_type_filter'];
      if (tf != null && _types.contains(tf)) _typeFilter = tf;
      _selectCustomer(m.first);
    } catch (_) {}
  }

  void _persist() {
    try {
      final s = html.window.localStorage;
      if (_selectedCustomer != null) {
        s['ledger_customer_id'] = _selectedCustomer!['id'] as String;
      } else {
        s.remove('ledger_customer_id');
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
    final keep = _selectedCustomer;
    await LedgerOfflineSave.run(
      context,
      noun: 'customers',
      allIds: [for (final c in _customers) c['id'] as String],
      findActive: () => LedgerOfflineSave.activeIds(orgId, 'sales_invoices', 'customer_id'),
      loadOne: (id) async {
        await _loadLedger(id);
        await _loadPendingCheques(id);
        await _loadSamples(id);
      },
      afterwards: () {
        if (keep != null && mounted) _selectCustomer(keep);
      },
    );
  }

  Future<void> _refresh() async {
    final id = _selectedCustomer?['id'] as String?;
    if (id == null) return;
    await _loadLedger(id);
    _loadPendingCheques(id);
    _loadSamples(id);
  }

  Future<void> _loadLedger(String customerId) async {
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
    Future<void> secSI() async {
    // 1. Sales Invoices -> Debit
    try {
      // Org-wide: a customer's receivable is owed to the org, not a branch.
      final sis = await client.from('sales_invoices').select('*, sales_orders(remarks)')
          .eq('org_id', orgId).eq('customer_id', customerId);
      for (final si in sis as List) {
        // A voided invoice was reversed out of (or never posted to) the general
        // ledger, so it must not appear as a receivable here. Without this guard
        // a voided draft still showed as an owed debit, inflating the balance
        // (e.g. two voided SIs adding 24,200 to a real 12,100).
        if (si['is_voided'] == true) continue;
        // A draft (unlocked) invoice hasn't been posted to the books yet, so it
        // isn't owed — leave it out, or the ledger disagrees with the balances.
        if (si.containsKey('is_locked') && si['is_locked'] != true) continue;
        final total = ((si['total'] ?? si['total_amount'] ?? si['grand_total'] ?? si['net_amount']) as num?)?.toDouble() ?? 0;
        final vno = ((si['invoice_number'] ?? si['voucher_number'] ?? si['si_number'] ?? '') as String);
        final date = extractDate(si as Map, const ['voucher_date', 'invoice_date', 'si_date', 'date', 'posted_at', 'created_at']);
        if (total > 0) {
          final siRmk = (si['remarks'] as String?)?.trim() ?? '';
          final soRmk = (si['sales_orders']?['remarks'] as String?)?.trim() ?? '';
          final rmk = siRmk.isNotEmpty ? siRmk : soRmk;
          entries.add({
            'date': date, 'voucher': vno,
            'description': rmk,
            'debit': total, 'credit': 0.0, 'id': si['id'] as String?, 'type': 'Sales Invoice',
          });
        }
      }
    } catch (e) { errors.add('SI: ' + e.toString()); }
    }

    Future<void> secPOS() async {
    // 2. POS Transactions -> Sale or Return
    try {
      final List posTxns = await client.from('pos_transactions').select('*')
          .eq('org_id', orgId).eq('customer_id', customerId);
      final posMap = <String, Map<String, dynamic>>{};
      for (final t in posTxns) {
        final tid = t['id'];
        if (tid is String) posMap[tid] = Map<String, dynamic>.from(t as Map);
      }
      for (final t in posTxns) {
        final ttotalRaw = (t['total'] as num?)?.toDouble() ?? 0;
        final ttype = (t['transaction_type'] as String?) ?? 'sale';
        if (ttype == 'expense' || ttotalRaw == 0) continue;
        final vnoRaw = ((t['transaction_number'] ?? '') as String);
        final tid = (t['id'] as String? ?? '');
        final shortTid = tid.length > 8 ? tid.substring(tid.length - 8) : tid;
        final vno = vnoRaw.isNotEmpty ? vnoRaw : ('POS-' + shortTid);
        final isReturn = ttype == 'return' || ttotalRaw < 0;
        final amt = ttotalRaw.abs();
        String refTrxNo = '';
        Map<String, dynamic>? origTxn;
        if (isReturn) {
          for (final f in const ['reference_transaction_id', 'original_transaction_id', 'parent_transaction_id', 'ref_transaction_id', 'reference_id']) {
            final refId = t[f];
            if (refId is String && refId.isNotEmpty) {
              final orig = posMap[refId];
              if (orig != null) {
                origTxn = orig;
                refTrxNo = (orig['transaction_number'] as String?) ?? '';
              }
              break;
            }
          }
        }

        // A customer ledger should be a COMPLETE account of the relationship,
        // not just the unpaid slice — so every POS transaction is shown at full
        // value, followed by whatever was settled on the spot. The balance then
        // nets to what is actually outstanding.
        //
        //   Cash sale 4,940 →  Dr 4,940 (sale)  then  Cr 4,940 (cash paid)  → bal 0
        //   Credit sale     →  Dr full          , no settlement line         → bal = full
        //   Part-paid 5,000/2,000 → Dr 5,000, Cr 2,000                       → bal 3,000
        //
        // Previously the ledger debited the full total and never credited the
        // cash paid, so a cash sale looked like an unpaid receivable (Hamza
        // Abbas Bakhsh: 4,940 cash sale showing as 4,940 owed, while POS Customer
        // History and the GL both correctly said 0.00).
        //
        // The settlement line is SYNTHESISED from amount_paid, not read from a
        // document: post_pos_money books a cash sale straight to Dr Cash / Cr POS
        // Sales with no CRV, so nothing else in this ledger credits it and there
        // is no double-count risk.
        final dateStr = ((t['transacted_at'] ?? t['created_at'] ?? '') as String);

        if (isReturn) {
          // Full return value credited back to the customer…
          entries.add({
            'date': dateStr,
            'voucher': vno,
            'description': refTrxNo.isNotEmpty ? 'Ref ' + refTrxNo : '',
            'debit': 0.0,
            'credit': amt,
            'id': tid.isNotEmpty ? tid : null, 'type': 'POS Return',
          });
          // …less the part handed back in cash from the drawer, which never
          // touched the account. Only the credit portion of the ORIGINAL sale
          // stays on the ledger.
          double cashRefund = amt;
          // The cashier's choice on the return wins (same rule as the
          // accounts): "Cash" = paid from the drawer, "Customer Account" =
          // credited to the account. Older returns without a choice: split.
          final pm = ((t['payment_method'] as String?) ?? '').trim();
          if (pm == 'Cash') {
            cashRefund = amt;
          } else if (pm == 'Customer Account') {
            cashRefund = 0;
          } else if (origTxn != null) {
            final origTotal = (origTxn['total'] as num?)?.toDouble() ?? 0;
            final origPaid = (origTxn['amount_paid'] as num?)?.toDouble() ?? origTotal;
            final arPortion = (origTotal - origPaid).clamp(0.0, amt).toDouble();
            cashRefund = amt - arPortion;
          } else {
            cashRefund = 0; // original unknown — leave the credit on the account
          }
          if (cashRefund > 0) {
            entries.add({
              'date': dateStr,
              'voucher': vno,
              'description': 'Cash refund',
              'debit': cashRefund,
              'credit': 0.0,
              'id': tid.isNotEmpty ? tid : null, 'type': 'POS Refund (Cash)',
            });
          }
        } else {
          // The sale, at full value.
          entries.add({
            'date': dateStr,
            'voucher': vno,
            'description': '',
            'debit': amt,
            'credit': 0.0,
            'id': tid.isNotEmpty ? tid : null, 'type': 'POS Sale',
          });
          // Whatever was paid at the till, settling it then and there.
          final paid = ((t['amount_paid'] as num?)?.toDouble() ?? amt).clamp(0.0, amt).toDouble();
          if (paid > 0) {
            entries.add({
              'date': dateStr,
              'voucher': vno,
              'description': 'Paid at POS',
              'debit': 0.0,
              'credit': paid,
              'id': tid.isNotEmpty ? tid : null, 'type': 'POS Payment',
            });
          }
        }
      }
    } catch (e) { errors.add('POS: ' + e.toString()); }
    }

    Future<void> secSRI() async {
    // 3. Sale Return Invoices (SRI) -> Credit
    String? sriTable;
    int sriRows = 0;
    int sriAdded = 0;
    Map? firstSriRow;
    for (final tbl in const ['sales_return_invoices', 'sale_return_invoices', 'sales_returns', 'sale_returns', 'sri_vouchers', 'srn_vouchers', 'sri']) {
      try {
        final rows = await client.from(tbl).select('*')
            .eq('org_id', orgId).eq('customer_id', customerId);
        sriTable = tbl;
        sriRows = (rows as List).length;
        if (sriRows > 0) firstSriRow = rows.first as Map;
        for (final sr in rows) {
          // Same rule as invoices: a voided return isn't on the books.
          if (sr['is_voided'] == true) continue;
          final total = ((sr['total'] ?? sr['total_amount'] ?? sr['grand_total'] ?? sr['amount'] ?? sr['net_amount'] ?? sr['return_total'] ?? sr['refund_amount'] ?? sr['value'] ?? sr['subtotal']) as num?)?.toDouble() ?? 0;
          final vno = ((sr['invoice_number'] ?? sr['return_number'] ?? sr['srn_number'] ?? sr['sri_number'] ?? sr['voucher_number'] ?? sr['return_no'] ?? '') as String);
          final date = extractDate(sr as Map, const ['return_date', 'invoice_date', 'voucher_date', 'sri_date', 'srn_date', 'date', 'posted_at', 'created_at']);
          if (total > 0) {
            entries.add({
              'date': date, 'voucher': vno,
              'description': (sr['remarks'] as String?)?.trim() ?? '',
              'debit': 0.0, 'credit': total, 'id': sr['id'] as String?, 'type': 'Sale Return',
            });
            sriAdded++;
          }
        }
        break;
      } catch (_) { continue; }
    }
    }
    // SRI diagnostics removed: a customer with no sale returns is a normal
    // state, not an error worth surfacing in a banner. Real load exceptions are
    // still reported via the catch blocks above. (sriTable/sriRows/sriAdded/
    // firstSriRow remain assigned in the loop but are no longer read -- the
    // resulting analyzer infos are harmless and do not fail the build.)

    Future<void> secCRV() async {
    // 4. CRV -> Credit (customer paid us)
    // This party's lines first, then only THEIR posted headers (was: every
    // posted CRV in the org, then an id list in the URL — slow, and capped at
    // the 1000-row API limit).
    try {
      final crvLines = await client.from('crv_voucher_lines')
          .select('amount, description, voucher_id')
          .eq('account_id', customerId).eq('account_type', 'customer');
      final crvIds = (crvLines as List).map((l) => l['voucher_id'] as String).toSet().toList();
      if (crvIds.isNotEmpty) {
        final crvVouchers = await _headersById('crv_vouchers', crvIds, orgId);
        final crvMap = {for (final v in crvVouchers) v['id'] as String: v};
        Map? firstNoDate;
        for (final line in crvLines as List) {
          final v = crvMap[line['voucher_id'] as String]; if (v == null) continue;
          final date = extractDate(v as Map, const ['voucher_date', 'value_date', 'transaction_date', 'date', 'posted_at', 'posted_date', 'created_at', 'created_date', 'updated_at']);
          if (date.isEmpty && firstNoDate == null) firstNoDate = v;
          entries.add({
            'date': date,
            'voucher': (v['voucher_number'] as String?) ?? '',
            'description': (line['description'] as String?)?.trim() ?? '',
            'debit': 0.0, 'credit': (line['amount'] as num?)?.toDouble() ?? 0,
            'id': v['id'] as String?, 'type': 'Receipt (CRV)',
          });
        }
        if (firstNoDate != null) {
          final fields = firstNoDate.keys.toList().join(', ');
          errors.add('CRV missing date. Available fields: ' + fields);
          for (final f in const ['voucher_date', 'posted_at', 'created_at']) {
            errors.add('CRV.' + f + ' = ' + (firstNoDate[f]?.toString() ?? 'null'));
          }
        }
      }
    } catch (e) { errors.add('CRV: ' + e.toString()); }
    }

    Future<void> secCPV() async {
    // 5. CPV -> Debit (we paid customer)
    try {
      final cpvLines = await client.from('cpv_voucher_lines')
          .select('amount, description, voucher_id')
          .eq('account_id', customerId).eq('account_type', 'customer');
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
            'description': (line['description'] as String?)?.trim() ?? '',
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
          .eq('party_id', customerId);
      final jvIds = (jvLines as List).map((l) => l['entry_id'] as String).toSet().toList();
      final jvHeaders = jvIds.isEmpty ? const <Map<String, dynamic>>[] : await _headersById('journal_entries', jvIds, orgId,
          select: '*',
          refTypes: const ['jv', 'opening_jv', 'opening_balance']);
      // Voided JVs and their reversals are left out (back-office; they net to zero).
      final jvMap = {for (final v in jvHeaders) if (!isVoidPair(v)) v['id'] as String: v};
      if (jvMap.isNotEmpty) {
        for (final line in jvLines as List) {
          final v = jvMap[line['entry_id'] as String]; if (v == null) continue;
          final refType = (v['reference_type'] as String?) ?? 'jv';
          final isOpening = refType == 'opening_jv' || refType == 'opening_balance';
          final date = extractDate(v as Map, const ['entry_date', 'posted_at', 'created_at']);
          final vno = (v['entry_number'] as String?) ?? '';
          final lineDesc = (line['description'] as String?) ?? '';
          entries.add({
            'date': date, 'voucher': vno,
            'description': lineDesc.isNotEmpty ? lineDesc : ((v['description'] as String?)?.trim() ?? ''),
            'debit': (line['debit'] as num?)?.toDouble() ?? 0,
            'credit': (line['credit'] as num?)?.toDouble() ?? 0,
            'id': v['id'] as String?, 'type': isOpening ? 'Opening Balance' : 'Journal (JV)',
          });
        }
      }
    } catch (e) { errors.add('JV: ' + e.toString()); }
    }

    await Future.wait([secSI(), secPOS(), secSRI(), secCRV(), secCPV(), secJV()]);
    if (!mounted || seq != _ledgerSeq) return; // a newer selection took over

    // Dart's sort is not stable, so entries sharing a timestamp (a POS sale and
    // the payment that settles it are written with the same transacted_at) could
    // otherwise come out payment-first, making the running balance dip negative.
    // _seq orders them: the document line, then its settlement.
    int seqOf(Map<String, dynamic> e) {
      switch (e['type'] as String? ?? '') {
        case 'POS Payment':
        case 'POS Refund (Cash)':
          return 1; // settlement always follows the document it settles
        default:
          return 0;
      }
    }
    // An opening balance is the starting point of the account: on the same day it
    // always sorts before every other entry, whatever time the others carry.
    String dayOf(Map<String, dynamic> e) { final d = e['date'] as String; return d.length > 10 ? d.substring(0, 10) : d; }
    int openRank(Map<String, dynamic> e) => (e['type'] as String? ?? '') == 'Opening Balance' ? 0 : 1;
    entries.sort((a, b) {
      final day = dayOf(a).compareTo(dayOf(b));
      if (day != 0) return day;
      final o = openRank(a).compareTo(openRank(b));
      if (o != 0) return o;
      final d = (a['date'] as String).compareTo(b['date'] as String);
      if (d != 0) return d;
      return seqOf(a).compareTo(seqOf(b));
    });
    double bal = 0;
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

  // Pending post-dated cheques (BRV lines) for the selected customer. These are
  // memo-only: they have no GL entry, so they are NOT part of _entries / balance
  // / aging. Shown in a separate card so collections are visible.
  Future<void> _loadPendingCheques(String customerId) async {
    final orgId = _orgId;
    if (orgId == null) return;
    try {
      final client = Supabase.instance.client;
      // Customer is per-LINE in the PDC schema, so filter the lines directly.
      final lines = await client
          .from('pdc_voucher_lines')
          .select('voucher_id, bank, description, cheque_no, cheque_date, amount, status')
          .eq('org_id', orgId)
          .eq('customer_id', customerId)
          .eq('status', 'pending');
      final lineList = List<Map<String, dynamic>>.from(lines as List);
      if (lineList.isEmpty) {
        if (mounted) setState(() => _pendingCheques = []);
        return;
      }
      final vids =
          lineList.map((l) => l['voucher_id'] as String).toSet().toList();
      final hdrs = await client
          .from('pdc_vouchers')
          .select('id, voucher_number')
          .inFilter('id', vids);
      final numById = {
        for (final h in hdrs as List)
          h['id'] as String: (h['voucher_number'] as String? ?? '')
      };
      final list = lineList
          .map((l) => {
                'voucher_number': numById[l['voucher_id']] ?? '',
                'bank': l['bank'] as String? ?? '',
                'description': l['description'] as String? ?? '',
                'cheque_no': l['cheque_no'] as String? ?? '',
                'cheque_date': l['cheque_date'] as String?,
                'amount': (l['amount'] as num?)?.toDouble() ?? 0.0,
              })
          .toList();
      list.sort((a, b) => (a['cheque_date'] as String? ?? '')
          .compareTo(b['cheque_date'] as String? ?? ''));
      if (mounted) setState(() => _pendingCheques = list);
    } catch (_) {
      if (mounted) setState(() => _pendingCheques = []);
    }
  }

  // Samples still out with this customer (memo only: no effect on the balance). Returned and
  // converted ones stay in the Sample Report. Only for people who can open the Sample Report.
  bool get _canSeeSamples {
    final r = ref.read(currentUserProvider)?.role;
    if (r == WebUserRole.admin || r == WebUserRole.masterAdmin || r == WebUserRole.superAdmin) return true;
    final access = ref.read(accessSyncProvider);
    final branchId = ref.read(selectedBranchProvider)?['id'] as String?;
    return access != null && access.canAccessRouteAt('/erp/sample-report', branchId);
  }

  Future<void> _loadSamples(String customerId) async {
    final orgId = _orgId;
    if (orgId == null || !_canSeeSamples) {
      if (mounted) setState(() => _samples = []);
      return;
    }
    try {
      final res = await Supabase.instance.client.rpc('sample_issues_list', params: {
        'p_org': orgId, 'p_from': null, 'p_to': null, 'p_customer': customerId, 'p_only_open': true,
      });
      final list = List<Map<String, dynamic>>.from((res as List).map((e) => Map<String, dynamic>.from(e as Map)));
      if (mounted) setState(() => _samples = list);
    } catch (_) {
      // Before SQL 562 is run there is nothing to show; stay quiet.
      if (mounted) setState(() => _samples = []);
    }
  }

  Widget _buildSamplesCard() {
    String q(num v) => v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(2);
    final out = _samples.where((s) => s['status'] == 'issued' || s['status'] == 'partly_returned').length;
    final overdue = _samples.where((s) => s['overdue'] == true).length;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: const Color(0xFFF0F9FF),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFF38BDF8).withOpacity(0.5)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
          child: Row(children: [
            const Icon(Icons.inventory_2_outlined, size: 16, color: Color(0xFF0284C7)),
            const SizedBox(width: 8),
            const Text('Samples Out', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
            const SizedBox(width: 10),
            const Expanded(
                child: Text('Memo only — not included in the balance or aging',
                    style: TextStyle(fontSize: 11, color: AppTheme.textSecondary))),
            Text('$out out${overdue > 0 ? ' · $overdue overdue' : ''}',
                style: TextStyle(
                    fontWeight: FontWeight.w800, fontSize: 12, color: overdue > 0 ? AppTheme.danger : const Color(0xFF0284C7))),
          ]),
        ),
        const Divider(height: 1),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 190),
          child: ListView.separated(
            shrinkWrap: true,
            padding: EdgeInsets.zero,
            itemCount: _samples.length,
            separatorBuilder: (_, __) => const Divider(height: 1, color: AppTheme.border),
            itemBuilder: (_, i) {
              final s = _samples[i];
              final dt = DateTime.tryParse('${s['issue_date']}');
              final items = [for (final it in (s['items'] as List? ?? const [])) it as Map];
              final lines = items
                  .map((it) => '${it['name']} × ${q(it['quantity'] as num)}'
                      '${(it['returned_qty'] as num) > 0 ? ' (back ${q(it['returned_qty'] as num)})' : ''}')
                  .join(', ');
              final status = switch ('${s['status']}') {
                'returned' => 'Returned',
                'converted' => 'Converted to ${s['so_number'] ?? 'SO'}',
                'partly_returned' => 'Partly returned',
                _ => 'Out',
              };
              return InkWell(
                onTap: () => context.go('/erp/sample-report'),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                  child: Row(children: [
                    SizedBox(width: 110, child: Text('${s['voucher_number']}', style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600))),
                    SizedBox(
                        width: 90,
                        child: Text(dt == null ? '-' : DateFormat('d MMM yy').format(dt),
                            style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary))),
                    Expanded(child: Text('$lines — ${s['remark']}', style: const TextStyle(fontSize: 11), overflow: TextOverflow.ellipsis)),
                    const SizedBox(width: 8),
                    Text(s['overdue'] == true ? '$status · overdue ${s['days_overdue']}d' : status,
                        style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: s['overdue'] == true ? AppTheme.danger : AppTheme.textSecondary)),
                  ]),
                ),
              );
            },
          ),
        ),
      ]),
    );
  }

  Widget _buildPdcCard() {
    final total =
        _pendingCheques.fold<double>(0, (s, c) => s + (c['amount'] as double));
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF8E1),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.orange.withOpacity(0.4)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
          child: Row(children: [
            const Icon(Icons.schedule, size: 16, color: Colors.orange),
            const SizedBox(width: 8),
            const Text('Pending Cheques (PDC)',
                style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
            const SizedBox(width: 10),
            const Expanded(
                child: Text(
                    'Memo only — not included in the balance or aging until cleared',
                    style:
                        TextStyle(fontSize: 11, color: AppTheme.textSecondary))),
            Text('Rs. ${money(total)}',
                style: const TextStyle(
                    fontWeight: FontWeight.w800,
                    fontSize: 13,
                    color: Colors.orange)),
          ]),
        ),
        const Divider(height: 1),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 150),
          child: ListView.separated(
            shrinkWrap: true,
            padding: EdgeInsets.zero,
            itemCount: _pendingCheques.length,
            separatorBuilder: (_, __) =>
                const Divider(height: 1, color: AppTheme.border),
            itemBuilder: (_, i) {
              final c = _pendingCheques[i];
              final cd = c['cheque_date'] as String?;
              final dt = cd != null ? DateTime.tryParse(cd) : null;
              final dateStr = dt != null ? DateFormat('d MMM yy').format(dt) : '-';
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                child: Row(children: [
                  SizedBox(
                      width: 110,
                      child: Text(c['voucher_number'] as String,
                          style: const TextStyle(
                              fontSize: 11, fontWeight: FontWeight.w600))),
                  SizedBox(
                      width: 90,
                      child: Text(dateStr,
                          style: const TextStyle(
                              fontSize: 11, color: AppTheme.textSecondary))),
                  Expanded(
                      child: Text(
                          [
                            if ((c['cheque_no'] as String? ?? '').isNotEmpty)
                              'Chq ${c['cheque_no']}',
                            if ((c['bank'] as String? ?? '').isNotEmpty)
                              c['bank'] as String,
                            if ((c['description'] as String? ?? '').isNotEmpty)
                              c['description'] as String,
                          ].join(' • '),
                          style: const TextStyle(fontSize: 11),
                          overflow: TextOverflow.ellipsis)),
                  Text('Rs. ${money(c['amount'] as double)}',
                      style: const TextStyle(
                          fontSize: 11, fontWeight: FontWeight.w600)),
                ]),
              );
            },
          ),
        ),
      ]),
    );
  }

  // ── Basic / Detailed view ────────────────────────────────────────────────
  Future<void> _loadParticulars() async {
    final party = _selectedCustomer?['id'] as String?;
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
    try { html.window.localStorage['cust_ledger_view'] = v ? 'detailed' : 'basic'; } catch (_) {}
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
      if (!matchesQuery('${e['description'] ?? ''} ${e['voucher'] ?? ''} ${_particularsOf(e)}', _entrySearchCtrl.text)) return false;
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

  /// The customer picker: one button that shows who is selected and opens the search window.
  Widget _customerButton() {
    final c = _selectedCustomer;
    final label = c == null ? 'Select customer' : '${c['shop_name'] ?? ''}${c['code'] != null ? ' (${c['code']})' : ''}';
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Flexible(
        child: OutlinedButton.icon(
          onPressed: _loadingCustomers ? null : _pickCustomer,
          icon: _loadingCustomers
              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.person_search_outlined, size: 18),
          label: Text(_loadingCustomers ? 'Loading customers…' : label, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, fontWeight: c == null ? FontWeight.w500 : FontWeight.w700)),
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
          tooltip: 'Clear customer',
          icon: const Icon(Icons.close, size: 16),
          onPressed: () {
            setState(() { _selectedCustomer = null; _entries = []; _pendingCheques = []; _samples = []; _searchCtrl.clear(); _showDropdown = false; });
            try { html.window.localStorage.remove('ledger_customer_id'); } catch (_) {}
          },
        ),
    ]);
  }

  Future<void> _pickCustomer() async {
    final picked = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => _CustomerPickerDialog(customers: _customers, selectedId: _selectedCustomer?['id'] as String?),
    );
    if (picked != null && mounted) _selectCustomer(picked);
  }

  @override
  Widget build(BuildContext context) {
    final branch = ref.watch(selectedBranchProvider);
    final display = _displayEntries;
    final opening = _openingBal;
    final (allDr, allCr) = _uptoTotals;
    final closing = allDr - allCr;
    double totalDebit = 0, totalCredit = 0;
    for (final e in display) { totalDebit += e['debit'] as double; totalCredit += e['credit'] as double; }
    final netBal = totalDebit - totalCredit;

    return GestureDetector(
      onTap: () { if (_showDropdown) setState(() => _showDropdown = false); },
      child: Container(
        color: AppTheme.background, padding: context.pagePadding,
        child: _page([
          if (_fromCbr)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: TextButton.icon(
                onPressed: () => context.go('/erp/customer-balance-report'),
                icon: const Icon(Icons.arrow_back, size: 16),
                label: const Text('Back to Customer Balance Report', style: TextStyle(fontSize: 12.5)),
                style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4)),
              ),
            ),
          // Desktop: title left, actions pinned hard right (a Wrap with
          // spaceBetween collapses to "buttons hugging the title" once the title
          // is narrow). Mobile: title on its own line, actions wrapping beneath.
          if (context.isMobile) ...[
            // One compact line on phones: title and branch side by side.
            Row(crossAxisAlignment: CrossAxisAlignment.baseline, textBaseline: TextBaseline.alphabetic, children: [
              const Text('Customer Ledger', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
              const SizedBox(width: 8),
              Expanded(child: Text(branch == null ? 'All Branches' : '${branch['name']}',
                  maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: AppTheme.textSecondary, fontSize: 12))),
            ]),
            if (_selectedCustomer != null && _entries.isNotEmpty && _mobileTools) ...[
              const SizedBox(height: 10),
              Wrap(spacing: 8, runSpacing: 8, children: [
                  PriceCheckButton(mode: PriceCheckMode.sale, partyId: _selectedCustomer!['id'] as String, partyName: '${_selectedCustomer!['shop_name'] ?? _selectedCustomer!['name'] ?? ''}'),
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
                  OutlinedButton.icon(
                    icon: const Icon(Icons.calendar_today_outlined, size: 15),
                    label: Text(
                      _dateFrom == null && _dateTo == null ? 'Date Range'
                        : '${_dateFrom == null ? '…' : DateFormat('d MMM').format(_dateFrom!)} – ${_dateTo == null ? '…' : DateFormat('d MMM').format(_dateTo!)}',
                      style: const TextStyle(fontSize: 12)),
                    onPressed: _pickDateRange,
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10)),
                  ),
                  OutlinedButton.icon(
                    icon: _agingLoading
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                      : Icon(Icons.hourglass_bottom_outlined, size: 16, color: Colors.orange.shade800),
                    label: Text('Show Aging', style: TextStyle(fontSize: 12, color: Colors.orange.shade800)),
                    onPressed: _agingLoading ? null : _showAging,
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      side: BorderSide(color: Colors.orange.shade300)),
                  ),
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
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10), side: BorderSide(color: Colors.green.shade300)),
                  ),
                ]),
            ],
          ] else
            LayoutBuilder(builder: (_, cc) {
              final narrow = cc.maxWidth < 640;
              final titleBlock = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Customer Ledger', style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w800)),
                Text(branch == null ? 'All Branches' : 'Branch: ${branch['name']}',
                    style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13)),
              ]);
              final actions = (_selectedCustomer != null && _entries.isNotEmpty)
                ? Wrap(spacing: 8, runSpacing: 8, children: [
                  PriceCheckButton(mode: PriceCheckMode.sale, partyId: _selectedCustomer!['id'] as String, partyName: '${_selectedCustomer!['shop_name'] ?? _selectedCustomer!['name'] ?? ''}'),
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
                  OutlinedButton.icon(
                    icon: const Icon(Icons.calendar_today_outlined, size: 15),
                    label: Text(
                      _dateFrom == null && _dateTo == null ? 'Date Range'
                        : '${_dateFrom == null ? '…' : DateFormat('d MMM').format(_dateFrom!)} – ${_dateTo == null ? '…' : DateFormat('d MMM').format(_dateTo!)}',
                      style: const TextStyle(fontSize: 12)),
                    onPressed: _pickDateRange,
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10)),
                  ),
                  OutlinedButton.icon(
                    icon: _agingLoading
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                      : Icon(Icons.hourglass_bottom_outlined, size: 16, color: Colors.orange.shade800),
                    label: Text('Show Aging', style: TextStyle(fontSize: 12, color: Colors.orange.shade800)),
                    onPressed: _agingLoading ? null : _showAging,
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      side: BorderSide(color: Colors.orange.shade300)),
                  ),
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
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10), side: BorderSide(color: Colors.green.shade300)),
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
          SizedBox(height: context.isMobile ? 8 : 16),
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
          Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
            // The customer is chosen in a large search window (a button, not an inline field):
            // it keeps the header short, and the three totals sit beside it.
            Flexible(
              fit: context.isMobile ? FlexFit.tight : FlexFit.loose,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: context.isMobile ? double.infinity : 340),
                child: _customerButton(),
              ),
            ),
            if (!context.isMobile && _selectedCustomer != null && _entries.isNotEmpty) ...[
              const SizedBox(width: 12),
              Expanded(
                child: Wrap(spacing: 10, runSpacing: 8, children: [
                  _Stat(label: _dated ? 'Debit · selected period' : 'Debit', value: 'Rs. ${money(totalDebit)}', color: AppTheme.primary),
                  _Stat(label: _dated ? 'Credit · selected period' : 'Credit', value: 'Rs. ${money(totalCredit)}', color: Colors.green.shade700),
                  _Stat(label: _dated ? 'Net · selected period' : 'Net Balance', value: 'Rs. ${money(netBal)}', color: netBal > 0 ? AppTheme.danger : Colors.green.shade700),
                ]),
              ),
            ],
            if (_selectedCustomer != null && (_dateFrom != null || _dateTo != null)) ...[
              const SizedBox(width: 6),
              TextButton(onPressed: () => setState(() { _dateFrom = null; _dateTo = null; }), child: const Text('Clear', style: TextStyle(fontSize: 12))),
            ],
          ]),
          SizedBox(height: context.isMobile ? 8 : 12),
          // Phone: one summary line; tap "Filters" to show cards, search and actions.
          if (_selectedCustomer != null && _entries.isNotEmpty && context.isMobile)
            _mobileStrip(display.length, _dated ? 'Balance as of $_uptoLabel' : 'Net balance', _dated ? closing : netBal),
          if (_selectedCustomer != null && _entries.isNotEmpty && (!context.isMobile || _mobileTools)) ...[
            // Three stats in a Row give ~70px each on a phone — enough to stack
            // "N-e-t" vertically. Wrap gives them a real width instead.
            // On desktop these three sit beside the customer button, above.
            if (context.isMobile) AdaptiveKpiRow(children: [
              _Stat(label: _dated ? 'Debit · selected period' : 'Total Debit', value: 'Rs. ${money(totalDebit)}', color: AppTheme.primary),
              _Stat(label: _dated ? 'Credit · selected period' : 'Total Credit', value: 'Rs. ${money(totalCredit)}', color: Colors.green.shade700),
              _Stat(label: _dated ? 'Net · selected period' : 'Net Balance', value: 'Rs. ${money(netBal)}', color: netBal > 0 ? AppTheme.danger : Colors.green.shade700),
            ]),
            // A date range also shows the ledger from its very beginning.
            if (_dated) ...[
              SizedBox(height: context.isMobile ? 8 : 0),
              AdaptiveKpiRow(children: [
                if (_dateFrom != null)
                  _Stat(label: 'Opening · before $_fromLabel', value: 'Rs. ${money(opening)}', color: AppTheme.textSecondary),
                _Stat(label: 'Debit · from beginning', value: 'Rs. ${money(allDr)}', color: AppTheme.primary),
                _Stat(label: 'Credit · from beginning', value: 'Rs. ${money(allCr)}', color: Colors.green.shade700),
                _Stat(label: 'Balance as of $_uptoLabel', value: 'Rs. ${money(closing)}', color: closing > 0 ? AppTheme.danger : Colors.green.shade700),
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
              if (!context.isMobile) ...[const SizedBox(width: 10), _viewToggle(), const SizedBox(width: 10), _fontControl(), const SizedBox(width: 10), _scrollToggle()],
            ]),
            if (context.isMobile) Padding(padding: const EdgeInsets.only(top: 8), child: Wrap(spacing: 10, runSpacing: 8, children: [_viewToggle(), _fontControl(), _scrollToggle()])),
            const SizedBox(height: 12),
          ],
          if (!_loading && _selectedCustomer != null && _pendingCheques.isNotEmpty) _buildPdcCard(),
          if (!_loading && _selectedCustomer != null && _samples.isNotEmpty) _buildSamplesCard(),
          if (_loading) _grow(const Center(child: CircularProgressIndicator()))
          else if (_selectedCustomer == null) _grow(Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.person_search_outlined, size: 52, color: AppTheme.textSecondary.withOpacity(0.3)),
            const SizedBox(height: 12),
            const Text('Search and select a customer to view their ledger', style: TextStyle(color: AppTheme.textSecondary, fontSize: 14)),
          ])))
          else _growTable(LedgerFont.scaled(_fs, AdaptiveTable<Map<String, dynamic>>(
            fullScroll: _fullScroll,
            rows: display,
            rowAlignment: _detailed ? CrossAxisAlignment.start : CrossAxisAlignment.center,
            empty: const Center(child: Text('No transactions found.', style: TextStyle(color: AppTheme.textSecondary))),
            columns: [
              AdaptiveColumn(
                label: 'Date', width: 90 * _fs,
                cell: (e) {
                  final dt = DateTime.tryParse(e['date'] as String? ?? '');
                  return Text(dt != null ? DateFormat('d MMM yy').format(dt) : '-', style: const TextStyle(fontSize: 12));
                },
              ),
              // Voucher is the card title on mobile: it is the thing you scan for.
              AdaptiveColumn(
                label: 'Voucher', width: 100 * _fs, isTitle: true,
                cell: (e) => MouseRegion(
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
                cell: (e) => _descCell(e),
              ),
              AdaptiveColumn(
                label: 'Type', width: 80 * _fs,
                cell: (e) {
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
                  final d = e['debit'] as double;
                  return Text(d > 0 ? 'Rs. ${money(d)}' : '-',
                    textAlign: TextAlign.right,
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: d > 0 ? AppTheme.primary : Colors.black26));
                },
              ),
              AdaptiveColumn(
                label: 'Credit', width: 110 * _fs, align: TextAlign.right,
                cell: (e) {
                  final c = e['credit'] as double;
                  return Text(c > 0 ? 'Rs. ${money(c)}' : '-',
                    textAlign: TextAlign.right,
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c > 0 ? Colors.green.shade700 : Colors.black26));
                },
              ),
              // Balance is the trailing figure on the mobile card — the number
              // a shopkeeper or an owner actually opens the ledger to see.
              AdaptiveColumn(
                label: 'Balance', width: 110 * _fs, align: TextAlign.right, isTrailing: true,
                cell: (e) {
                  final b = e['display_balance'] as double;
                  return Text('Rs. ${money(b)}',
                    textAlign: TextAlign.right,
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: b > 0 ? AppTheme.danger : Colors.green.shade700));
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
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: netBal > 0 ? AppTheme.danger : Colors.green.shade700)),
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
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: closing > 0 ? AppTheme.danger : Colors.green.shade700)),
                  ]),
                ],
              ]),
            ),
          ))),
        ]),
      ),
    );
  }

  Widget _mobileStrip(int n, String label, double bal) => Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
        child: Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('$label · $n entries', maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
              Text('Rs. ${money(bal)}',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: bal > 0 ? AppTheme.danger : Colors.green.shade700)),
            ]),
          ),
          if (_dated || _typeFilter != 'All' || _entrySearchCtrl.text.trim().isNotEmpty)
            const Padding(
              padding: EdgeInsets.only(right: 2),
              child: Icon(Icons.filter_alt, size: 16, color: AppTheme.primary),
            ),
          TextButton.icon(
            onPressed: () => setState(() => _mobileTools = !_mobileTools),
            icon: Icon(_mobileTools ? Icons.expand_less : Icons.tune, size: 18),
            label: Text(_mobileTools ? 'Hide' : 'Filters', style: const TextStyle(fontSize: 12.5)),
          ),
        ]),
      );

  Color _typeColor(String type) {
    switch (type) {
      case 'Sales Invoice': return Colors.indigo;
      case 'POS Sale': return Colors.purple;
      case 'POS Return': return Colors.deepOrange;
      case 'Sale Return': return Colors.amber.shade800;
      case 'Receipt (CRV)': return Colors.green;
      case 'Payment (CPV)': return Colors.orange;
      case 'Journal (JV)': return Colors.teal;
      default: return AppTheme.textSecondary;
    }
  }

  /// The date-range picker, lifted out of the old inline button so the header
  /// group and any future caller share one implementation.
  Future<void> _pickDateRange() async {
    final picked = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2020),
      lastDate: DateTime.now().add(const Duration(days: 365)),
      initialDateRange: (_dateFrom != null && _dateTo != null)
          ? DateTimeRange(start: _dateFrom!, end: _dateTo!) : null,
    );
    if (picked != null && mounted) {
      setState(() { _dateFrom = picked.start; _dateTo = picked.end; });
    }
  }

  /// Aging for the selected customer, straight from `rpc_customer_aging` — the
  /// same RPC Customer 360 and the Aging report use, so the buckets cannot drift
  /// from those screens.
  ///
  /// Deliberately fetches BEFORE showing anything. The previous version showed a
  /// spinner dialog and then popped it, but `Navigator.of(context)` here is the
  /// screen's navigator, not the dialog's — so the pop unwound the go_router
  /// route instead, leaving a white screen.
  bool _agingLoading = false;

  Future<void> _showAging() async {
    final cust = _selectedCustomer;
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (cust == null || orgId == null || _agingLoading) return;
    final custId = cust['id'] as String;

    setState(() => _agingLoading = true);

    // The RPC returns FIVE buckets: cur (0-30), b1 (31-60), b2 (61-90),
    // b3 (91-120), b4 (120+). Reading b1..b4 as if they were 0-30..60+ shifted
    // every figure one bucket and silently dropped `cur` — the popup showed
    // 31-60's value under "Current" and lost 15,010 entirely.
    double cur = 0, b1 = 0, b2 = 0, b3 = 0, b4 = 0, net = 0;
    final items = <Map<String, dynamic>>[];
    String? err;
    try {
      final client = Supabase.instance.client;
      final asOf = DateFormat('yyyy-MM-dd').format(DateTime.now());
      final params = {'p_org_id': orgId, 'p_as_of': asOf};

      final agg = await client.rpc('rpc_customer_aging', params: params) as List;
      for (final a in agg) {
        if ((a as Map)['customer_id'] == custId) {
          cur = (a['cur'] as num?)?.toDouble() ?? 0;
          b1 = (a['b1'] as num?)?.toDouble() ?? 0;
          b2 = (a['b2'] as num?)?.toDouble() ?? 0;
          b3 = (a['b3'] as num?)?.toDouble() ?? 0;
          b4 = (a['b4'] as num?)?.toDouble() ?? 0;
          net = (a['total'] as num?)?.toDouble() ?? 0;
          break;
        }
      }
      // Drill-down is best-effort: the buckets are the point.
      try {
        final det = await client.rpc('rpc_customer_aging_detail', params: params) as List;
        for (final d in det) {
          final m = d as Map;
          if (m['customer_id'] != custId) continue;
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
          Text('Aging — ${cust['shop_name'] ?? ''}',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
          Text('As of ${DateFormat('d MMM yyyy').format(DateTime.now())}',
              style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary, fontWeight: FontWeight.w400)),
        ]),
        content: SizedBox(
          width: context.isMobile ? double.maxFinite : 520,
          child: err != null
            ? Text('Could not load aging: $err',
                style: const TextStyle(fontSize: 12, color: AppTheme.danger))
            : SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                // Plain Wrap, not AdaptiveKpiRow: inside a dialog the width is
                // unbounded, and Expanded in an unbounded Row throws.
                LayoutBuilder(builder: (_, c) {
                  final w = c.maxWidth.isFinite
                      ? (c.maxWidth - 10) / 2
                      : 150.0;
                  // Same five buckets and the same boundaries as the Customer
                  // Aging report, so the two can never disagree.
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
                    const Text('Total Outstanding', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
                    const Spacer(),
                    Text('Rs. ${money(net)}',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800,
                            color: net > 0 ? AppTheme.danger : Colors.green.shade700)),
                  ]),
                ),
                if (items.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  const Text('Open documents',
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
          TextButton(
            // Pop the DIALOG's navigator, not the screen's.
            onPressed: () => Navigator.of(dialogCtx).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  void _exportCsv() {
    final display = _displayEntries;
    if (display.isEmpty || _selectedCustomer == null) return;
    final branch = ref.read(selectedBranchProvider);
    final buf = StringBuffer();
    String esc(String s) => '"' + s.replaceAll('"', '""') + '"';
    final cust = _selectedCustomer!;
    final custLabel = '${cust['shop_name']}${cust['code'] != null ? ' (${cust['code']})' : ''}';
    buf.writeln('Customer Ledger');
    buf.writeln('Customer,' + esc(custLabel));
    buf.writeln('Branch,' + esc((branch?['name'] as String?) ?? 'All Branches'));
    if (_dateFrom != null) buf.writeln('From,' + DateFormat('yyyy-MM-dd').format(_dateFrom!));
    if (_dateTo != null) buf.writeln('To,' + DateFormat('yyyy-MM-dd').format(_dateTo!));
    buf.writeln('Generated,' + DateFormat('yyyy-MM-dd HH:mm').format(DateTime.now()));
    buf.writeln('');
    buf.writeln('Date,Voucher,Description,Type,Debit,Credit,Balance');
    double td = 0, tc = 0;
    for (final e in display) {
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
    final safeName = (cust['shop_name'] as String).replaceAll(RegExp(r'[^A-Za-z0-9]+'), '_');
    final filename = 'ledger_' + safeName + '_' + DateFormat('yyyyMMdd').format(DateTime.now()) + '.csv';
    final anchor = html.AnchorElement(href: url)..download = filename..style.display = 'none';
    html.document.body!.append(anchor);
    anchor.click();
    Future.delayed(const Duration(seconds: 5), () { anchor.remove(); html.Url.revokeObjectUrl(url); });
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
    try {
      final client = Supabase.instance.client;
      switch (type) {
        case 'Sales Invoice':
          voucher = await client.from('sales_invoices').select('*, customers(shop_name, code)').eq('id', id).maybeSingle();
          if (voucher != null) lines = await client.from('sales_invoice_items').select('*, products(name, sku)').eq('invoice_id', id);
          break;
        case 'Sale Return':
          voucher = await client.from('sales_return_invoices').select('*, customers(shop_name, code)').eq('id', id).maybeSingle();
          if (voucher != null) lines = await client.from('sales_return_invoice_items').select('*, products(name, sku)').eq('invoice_id', id);
          break;
        case 'POS Sale':
        case 'POS Return':
          voucher = await client.from('pos_transactions').select('*, customers(shop_name, code)').eq('id', id).maybeSingle();
          if (voucher != null) lines = await client.from('pos_transaction_items').select('*, products(name, sku)').eq('transaction_id', id);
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
    if (!mounted) return;
    final v = voucher;
    if (v == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not load: ' + (err ?? 'not found'))));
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
      if (type == 'Sales Invoice') {
        final soId = v['so_id'] as String?;
        if (soId != null && soId.isNotEmpty) {
          final r = await client.from('sales_orders').select('voucher_number').eq('id', soId).maybeSingle();
          final n = r?['voucher_number'] as String?;
          if (n != null && n.isNotEmpty) refs['SO'] = n;
        }
        final doId = v['do_id'] as String?;
        if (doId != null && doId.isNotEmpty) {
          final r = await client.from('delivery_orders').select('voucher_number').eq('id', doId).maybeSingle();
          final n = r?['voucher_number'] as String?;
          if (n != null && n.isNotEmpty) refs['DC'] = n;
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
    final cust = v['customers'];
    final customerName = (cust is Map ? cust['shop_name'] as String? : null) ?? '';
    final customerCode = (cust is Map ? cust['code'] as String? : null) ?? '';
    double total = 0;
    if (isPR) {
      for (final ln in lines) { total += ((ln['amount']) as num?)?.toDouble() ?? 0; }
    } else {
      total = ((v['grand_total'] ?? v['total'] ?? v['total_amount'] ?? v['net_amount']) as num?)?.toDouble() ?? 0;
    }
    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 800, maxHeight: 700),
        child: Padding(
          padding: const EdgeInsets.all(20),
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
                if (customerName.isNotEmpty) Row(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.person, size: 13, color: AppTheme.textSecondary),
                  const SizedBox(width: 5),
                  Text(customerName + (customerCode.isNotEmpty ? ' (' + customerCode + ')' : ''), style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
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
            Expanded(flex: 2, child: Text('Rs. ' + money(price), textAlign: TextAlign.right, style: const TextStyle(fontSize: 12))),
            Expanded(flex: 2, child: Text(lineDisc.abs() < 0.01 ? '—' : 'Rs. ' + money(lineDisc), textAlign: TextAlign.right, style: TextStyle(fontSize: 12, color: lineDisc.abs() < 0.01 ? AppTheme.textSecondary : AppTheme.danger))),
            Expanded(flex: 2, child: Text('Rs. ' + money(lineTotal), textAlign: TextAlign.right, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600))),
          ]),
        );
      }),
    ]);
  }

  // Build the ledger as a real PDF and hand it to the device's native share
  // sheet (WhatsApp, email, files…) — the shared item is the PDF file itself.
  /// Single source of truth for the ledger document. Both the Share button and
  /// the Print / Save-as-PDF button build from this, so the PDF a party receives
  /// via WhatsApp is byte-for-byte identical to the printed / saved one.
  LedgerDoc? _buildLedgerDoc() {
    final display = _displayEntries;
    if ((display.isEmpty && _pendingCheques.isEmpty) || _selectedCustomer == null) return null;
    final branch = ref.read(selectedBranchProvider);
    double td = 0, tc = 0;
    for (final e in display) { td += e['debit'] as double; tc += e['credit'] as double; }
    final (aDr, aCr) = _uptoTotals;
    final closingDoc = aDr - aCr;
    final netBal = td - tc;
    final cust = _selectedCustomer!;
    final customerName = (cust['shop_name'] as String?) ?? '';
    final customerCode = (cust['code'] as String?) ?? '';
    final branchName = (branch?['name'] as String?) ?? 'All Branches';
    final genTime = DateFormat(orgTime('d MMM yyyy, h:mm a')).format(DateTime.now());
    final period = (_dateFrom != null || _dateTo != null)
      ? (_dateFrom != null ? DateFormat('d MMM yy').format(_dateFrom!) : 'Beginning') + ' to ' + (_dateTo != null ? DateFormat('d MMM yy').format(_dateTo!) : 'Today')
      : '';
    final lines = <LedgerLine>[];
    for (final e in display) {
      final dt = DateTime.tryParse(e['date'] as String? ?? '');
      final date = dt != null ? DateFormat('d MMM yy').format(dt) : '-';
      final debit = e['debit'] as double; final credit = e['credit'] as double;
      lines.add(LedgerLine(date, e['voucher'] as String? ?? '', _pdfDetail(e) == null ? _exportDesc(e) : ((e['description'] as String?) ?? ''), e['type'] as String? ?? '',
        debit > 0 ? money(debit) : '-', credit > 0 ? money(credit) : '-', money(e['display_balance'] as double),
        items: _pdfDetail(e)?.items ?? const [], extras: _pdfDetail(e)?.extras ?? ''));
    }
    final pdc = <LedgerPdc>[]; double pdcTotal = 0;
    for (final ch in _pendingCheques) {
      final amt = ch['amount'] as double; pdcTotal += amt;
      final cd = ch['cheque_date'] as String?; final dtc = cd != null ? DateTime.tryParse(cd) : null;
      final cdStr = dtc != null ? DateFormat('d MMM yy').format(dtc) : '-';
      final detail = [
        if ((ch['cheque_no'] as String? ?? '').isNotEmpty) 'Chq ' + (ch['cheque_no'] as String),
        if ((ch['bank'] as String? ?? '').isNotEmpty) (ch['bank'] as String),
        if ((ch['description'] as String? ?? '').isNotEmpty) (ch['description'] as String),
      ].join(' • ');
      pdc.add(LedgerPdc(ch['voucher_number'] as String? ?? '', cdStr, detail, money(amt)));
    }
    final fileBase = (customerName + '_' + DateFormat('d MMM yyyy').format(DateTime.now()) + '_Ledger')
        .replaceAll(RegExp(r'[^A-Za-z0-9 _,\-\.]'), '').trim();
    return LedgerDoc(
      docTitle: 'Customer Ledger', orgName: _showOrgName ? (ref.read(currentUserProvider)?.orgName ?? 'Opstation') : '',
      partyName: customerName, partyCode: customerCode, branchName: branchName,
      period: period, genTime: genTime, lines: lines,
      totalDebit: money(td), totalCredit: money(tc),
      openingLabel: _dateFrom != null ? 'Opening balance (before $_fromLabel)' : null,
      openingBalance: _dateFrom != null ? money(_openingBal) : null,
      overallLabel: _dated ? 'Total from beginning to $_uptoLabel' : null,
      overallDebit: _dated ? money(aDr) : null,
      overallCredit: _dated ? money(aCr) : null,
      overallBalance: _dated ? money(closingDoc) : null,
      netBalanceLabel: _dated
          ? (closingDoc >= 0 ? 'Balance Receivable as of $_uptoLabel: Rs. ' : 'Advance / Credit as of $_uptoLabel: Rs. ') + money(closingDoc.abs())
          : (netBal >= 0 ? 'Balance Receivable: Rs. ' : 'Advance / Credit: Rs. ') + money(netBal.abs()),
      netBalanceValue: 'Rs. ' + money(_dated ? closingDoc : netBal),
      netIsDanger: (_dated ? closingDoc : netBal) > 0, fileBase: fileBase,
      pdc: pdc, pdcTotal: pdc.isEmpty ? null : ('Rs. ' + money(pdcTotal)),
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

/// One aging bucket. No fixed width — AdaptiveKpiRow sizes it, so it is two-up
/// on a phone and four-across on desktop.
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

/// Large customer search window: type a name or code, arrow keys + Enter or a click to choose.
class _CustomerPickerDialog extends StatefulWidget {
  final List<Map<String, dynamic>> customers;
  final String? selectedId;
  const _CustomerPickerDialog({required this.customers, required this.selectedId});
  @override
  State<_CustomerPickerDialog> createState() => _CustomerPickerDialogState();
}

class _CustomerPickerDialogState extends State<_CustomerPickerDialog> {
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
        ? widget.customers
        : widget.customers.where((c) => matchesQuery('${c['shop_name'] ?? ''} ${c['code'] ?? ''}', query)).toList();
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
                const Icon(Icons.person_search_outlined, size: 22, color: AppTheme.primary),
                const SizedBox(width: 10),
                const Expanded(child: Text('Select customer', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800))),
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
                _matches == 0 ? 'No customer found' : (_matches > _limit ? 'Showing the first $_limit of $_matches. Type more to narrow it.' : '$_matches customer${_matches == 1 ? '' : 's'}'),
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
                                  Expanded(child: Text(c['shop_name'] as String? ?? '', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14, fontWeight: sel ? FontWeight.w800 : FontWeight.w500))),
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
