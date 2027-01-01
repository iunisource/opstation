// ignore_for_file: avoid_web_libraries_in_flutter
import '../../../core/utils/app_link.dart';
import 'dart:html' as html;
import 'package:opstation_web/core/utils/unique_id.dart';
import 'package:flutter/material.dart';
import '../widgets/duplicate_ref_guard.dart';
import '../../../core/widgets/saving_overlay.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/format/money.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/search/text_search.dart';
import '../../../core/layout/main_layout.dart';
import '../../auth/auth_controller.dart';
import '../../../core/pdf/cash_voucher_print.dart';
import '../../../core/pdf/payment_receipt_print.dart';
import 'pending_collections_sheet.dart';
import 'record_collection_dialog.dart';
import 'dart:async';
import 'collection_approval.dart';
import '../../../core/utils/friendly_error.dart';
import '../../../core/layout/narrow_layout.dart';
import '../widgets/opening_date_guard.dart';
import 'package:opstation_web/core/widgets/branch_empty_hint.dart';
import 'package:opstation_web/core/widgets/voucher_sort.dart';
import '../../../core/format/time_format.dart';
import '../services/voucher_prefix.dart';

class ErpReceiptVouchersScreen extends ConsumerStatefulWidget {
  const ErpReceiptVouchersScreen({super.key});
  @override ConsumerState<ErpReceiptVouchersScreen> createState() => _ErpReceiptVouchersScreenState();
}

class _ErpReceiptVouchersScreenState extends ConsumerState<ErpReceiptVouchersScreen> {
  List<Map<String, dynamic>> _vouchers = [];
  bool _drawerOpen = true;
  bool _mobileList = true; // phone: the voucher list or the voucher, one at a time
  bool _loadingList = true;
  String _listSearch = '';
  Map<String, dynamic>? _currentVoucher;

  final _voucherDateCtrl = TextEditingController();
  DateTime _voucherDate = DateTime.now();
  String? _cashAccountId;
  String _cashAccountName = '';
  String _cashAccSearch = '';
  bool _showCashDrop = false;
  String _status = 'draft';

  List<_VLine> _lines = [];
  // Total on a notifier so typing an amount rebuilds ONLY the total, not the
  // whole voucher — keeps long vouchers fast.
  final ValueNotifier<double> _totalVN = ValueNotifier<double>(0);
  void _refreshTotal() =>
      _totalVN.value = _lines.fold(0.0, (s, l) => s + (double.tryParse(l.amtCtrl.text) ?? 0));
  String? _pendingFocusId;
  List<Map<String, dynamic>> _auditTrail = [];
  List<Map<String, dynamic>> _coaList = [];
  List<Map<String, dynamic>> _supplierList = [];
  List<Map<String, dynamic>> _customerList = [];
  List<Map<String, dynamic>> _allAccounts = [];
  bool _loadingMaster = true;
  bool _saving = false;
  bool _paperless = false; // Admin Settings -> Go Paperless
  int _pendingCount = 0, _readyCount = 0;
  CollectionApprovalState _appr = const CollectionApprovalState(); // approval layer for collections
  int _awaitingCount = 0;
  Timer? _apprTimer; // keeps the Approvals / Pull counts fresh while the screen is open
  String _handNote = ''; // cash handed-in difference, saved in the voucher notes
  OverlayEntry? _ctxOverlay;

  String? get _orgId => ref.read(currentUserProvider)?.orgId;
  String? get _branchId => ref.read(selectedBranchProvider)?['id'] as String?;
  bool get _isLocked => _status == 'posted';

  @override void initState() {
    super.initState();
    _voucherDate = DateTime.now(); _voucherDateCtrl.text = DateFormat('dd MMM yyyy').format(_voucherDate);
    WidgetsBinding.instance.addPostFrameCallback((_) { _loadMaster(); _loadVouchersAndAutoSelect(); _loadPaperless(); _loadApproval(); _apprTimer = Timer.periodic(const Duration(seconds: 45), (_) { if (mounted && !_isLocked) _loadApproval(); }); });
    _addLine();
  }
  @override void dispose() { _apprTimer?.cancel(); _ctxOverlay?.remove(); _voucherDateCtrl.dispose(); _totalVN.dispose(); for (final l in _lines) {
    l.dispose();
  } super.dispose(); }

  void _snack(String m) { if (!mounted) return; ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating)); }

  Future<void> _loadMaster() async {
    final orgId = _orgId;
    if (orgId == null) { await Future.delayed(const Duration(milliseconds: 500)); if (mounted) _loadMaster(); return; }
    try {
      final res  = await Supabase.instance.client.rpc('get_voucher_master', params: {'p_org_id': orgId});
      final data = res as Map<String, dynamic>;
      final coa  = List<Map<String, dynamic>>.from((data['coa']       as List?) ?? []);
      final sup  = List<Map<String, dynamic>>.from((data['suppliers'] as List?) ?? []);
      final cus  = List<Map<String, dynamic>>.from((data['customers'] as List?) ?? []);
      // Postable accounts only — same rule as CPV. Show Level-4 detail accounts;
      // a Level-3 only when it has no children. Hide L1/L2 and any parent, so an
      // amount can never post to a group account (backed by the DB guard too).
      final coaParentIds = <String>{
        for (final a in coa) if (a['parent_id'] != null) a['parent_id'].toString()
      };
      int lvlOf(Map a) => a['level'] is num ? (a['level'] as num).toInt() : int.tryParse('${a['level']}') ?? 0;
      bool isLeaf(Map a) => !coaParentIds.contains(a['id'].toString());
      final coaPostable = coa.where((a) {
        final lvl = lvlOf(a);
        if (lvl >= 4) return isLeaf(a);
        if (lvl == 3) return isLeaf(a);
        return false;
      }).toList();
      final all = <Map<String, dynamic>>[
        ...coaPostable.map((a) => {'id': a['id'], 'label': '${a['code'] != null ? '${a['code']} — ' : ''}${a['name']}', 'sub': _typeLabel(a['account_type']), 'type': 'coa'}),
        ...sup.map((s) => {'id': s['id'], 'label': '${s['code'] != null ? '${s['code']} — ' : ''}${s['name']}', 'sub': 'Supplier', 'type': 'supplier'}),
        ...cus.map((c) => {'id': c['id'], 'label': '${c['code'] != null ? '${c['code']} — ' : ''}${c['shop_name'] ?? ''}', 'sub': 'Customer', 'type': 'customer'}),
      ];
      if (mounted) setState(() { _coaList = coa; _supplierList = sup; _customerList = cus; _allAccounts = all; _loadingMaster = false; });
    } catch (e) { if (mounted) { _snack(friendlyError('Could not load', e)); setState(() => _loadingMaster = false); } }
  }

  Future<void> _loadVouchers() async {
    final orgId = _orgId; if (orgId == null) return;
    setState(() => _loadingList = true);
    try {
      var q = Supabase.instance.client.from('crv_vouchers').select().eq('org_id', orgId);
      final bid = _branchId;
      if (bid != null) q = q.eq('branch_id', bid);
      final rows = await q.order('created_at', ascending: false).limit(200);
      if (mounted) setState(() { _vouchers = List<Map<String, dynamic>>.from(rows); _loadingList = false; });
    } catch (_) { if (mounted) setState(() => _loadingList = false); }
  }

  void _addLine() { final nl = _VLine(); setState(() { _lines.add(nl); _pendingFocusId = nl.id; }); _refreshTotal(); WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) setState(() => _pendingFocusId = null); }); }

  void _removeLine(int i) { setState(() { _lines[i].dispose(); _lines.removeAt(i); }); _refreshTotal(); if (_lines.isEmpty) _addLine(); }

  double get _total => _lines.fold(0.0, (s, l) => s + (double.tryParse(l.amtCtrl.text) ?? 0));

  List<Map<String, dynamic>> _filterAccounts(String q) {
    if (q.isEmpty) return _allAccounts.take(50).toList();
    final ql = q.toLowerCase();
    return _allAccounts.where((a) =>
      (a['label'] as String).toLowerCase().contains(ql) ||
      (a['sub'] as String).toLowerCase().contains(ql)
    ).take(200).toList();
  }

  List<Map<String, dynamic>> get _cashAccounts => _coaList.where((a) => !_coaList.any((b) => b['parent_id'] == a['id']) && (a['account_group'] == 'Current Assets')).map((a) => {'id': a['id'], 'label': '${a['code'] != null ? '${a['code']} — ' : ''}${a['name']}', 'type': a['account_type'] as String? ?? ''}).toList();

  static String _typeLabel(dynamic t) {
    switch (t) {
      case 'asset':     return 'Asset Account';
      case 'liability': return 'Liability Account';
      case 'equity':    return 'Equity Account';
      case 'revenue':   return 'Revenue Account';
      case 'expense':   return 'Expense Account';
      default:          return 'COA';
    }
  }


  Future<void> _loadVouchersAndAutoSelect() async {
    await _loadVouchers();
    if (!mounted) return;
    final href = html.window.location.href;
    final qIdx = href.indexOf('?');
    if (qIdx == -1) return;
    final params = Uri.splitQueryString(href.substring(qIdx + 1));
    final targetId = params['id'];
    if (targetId != null) {
      final matches = _vouchers.where((v) => v['voucher_number'] == targetId).toList();
      if (matches.isNotEmpty) _loadVoucher(matches.first);
    }
  }

  void _showCtxMenu(Offset pos, Map<String, dynamic> v) {
    _ctxOverlay?.remove();
    _ctxOverlay = OverlayEntry(builder: (_) => Stack(children: [
      Positioned.fill(child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () { _ctxOverlay?.remove(); _ctxOverlay = null; },
        onSecondaryTap: () { _ctxOverlay?.remove(); _ctxOverlay = null; },
      )),
      Positioned(left: pos.dx, top: pos.dy, child: Material(
        elevation: 8, borderRadius: BorderRadius.circular(8),
        child: IntrinsicWidth(child: Column(mainAxisSize: MainAxisSize.min, children: [
          InkWell(
            onTap: () {
              final vNum = v['voucher_number'] as String? ?? '';
              final href = html.window.location.href;
              final hashIdx = href.indexOf('#');
              final origin = hashIdx != -1 ? href.substring(0, hashIdx) : href;
              openAppLink(context, '/erp/receipt-vouchers?id=$vNum');
              _ctxOverlay?.remove(); _ctxOverlay = null;
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.open_in_new, size: 15, color: AppTheme.textSecondary),
                const SizedBox(width: 10),
                const Text('Open in new tab', style: TextStyle(fontSize: 13)),
              ]),
            ),
          ),
        ])),
      )),
    ]));
    Overlay.of(context).insert(_ctxOverlay!);
  }

  void _newVoucher() {
    _handNote = '';
    for (final l in _lines) {
      l.dispose();
    }
    setState(() { _mobileList = false; _currentVoucher = null; _cashAccountId = null; _cashAccountName = ''; _status = 'draft'; _lines = [_VLine()]; _voucherDate = DateTime.now(); _voucherDateCtrl.text = DateFormat('dd MMM yyyy').format(_voucherDate); });
    _refreshTotal();
  }

  Future<void> _loadVoucher(Map<String, dynamic> v) async {
    _handNote = '';
    try {
      final rows = await Supabase.instance.client.from('crv_voucher_lines').select().eq('voucher_id', v['id'] as String).order('line_order');
      for (final l in _lines) {
        l.dispose();
      }
      final newLines = (rows as List).map((r) { final l = _VLine(); l.accountId = r['account_id'] as String?; l.accountName = r['account_name'] as String? ?? ''; l.accountType = r['account_type'] as String? ?? 'coa'; l.descCtrl.text = r['description'] as String? ?? ''; l.amtCtrl.text = (r['amount'] as num?)?.toStringAsFixed(2) ?? ''; l.sourceType = r['source_type'] as String?; l.sourceId = r['source_id'] as String?; l.receiptNo = r['receipt_no'] as String?; l.manualRef = r['manual_ref'] as String?; return l; }).toList();
      if (mounted) { setState(() { _mobileList = false; _currentVoucher = v; _cashAccountId = v['cash_account_id'] as String?; _cashAccountName = v['cash_account_name'] as String? ?? ''; _status = v['status'] as String? ?? 'draft'; _lines = newLines.isEmpty ? [_VLine()] : newLines; _voucherDate = (() { final s = (v['voucher_date'] as String?) ?? ''; final iso = DateTime.tryParse(s); if (iso != null) return iso; try { return DateFormat('dd MMM yyyy').parse(s); } catch (_) {} return DateTime.now(); })(); _voucherDateCtrl.text = DateFormat('dd MMM yyyy').format(_voucherDate); }); _refreshTotal(); _loadAudit(v['id'] as String); }
    } catch (e) { _snack(friendlyError('Could not load', e)); }
  }

  Future<void> _save({bool post = false}) async {
    if (_saving) return; // guard: block double-submit (was duplicating lines/GL)
    if (_cashAccountId == null) { _snack('Select a cash account first'); return; }
    final validLines = _lines.where((l) => l.accountId != null).toList();
    if (validLines.isEmpty) { _snack('Add at least one line item'); return; }
    // No negative line amounts, and a positive total is required to post.
    if (validLines.any((l) => (double.tryParse(l.amtCtrl.text) ?? 0) < 0)) { _snack('Line amounts cannot be negative'); return; }
    if (post && validLines.fold<double>(0, (s, l) => s + (double.tryParse(l.amtCtrl.text) ?? 0)) <= 0) { _snack('Voucher total must be greater than zero to post'); return; }
    final orgId = _orgId; final bid = _branchId ?? ''; final userId = ref.read(currentUserProvider)?.id;
        final userName = ref.read(currentUserProvider)?.name ?? '';
    // Posting a receipt dated before the opening balance date: warn first.
    if (post && !await confirmPreOpeningDate(context, orgId: orgId, date: _voucherDate, doc: 'receipt')) return;
    if (!mounted) return;
    // Same receipt / transaction number already used in another CRV or CPV?
    final dupNote = orgId == null ? '' : await checkDuplicateRefs(context,
        orgId: orgId, narrations: [for (final l in validLines) l.descCtrl.text],
        amounts: [for (final l in validLines) double.tryParse(l.amtCtrl.text) ?? 0],
        voucherType: 'CRV', date: _voucherDate, branchId: bid,
        excludeVoucherId: _currentVoucher?['id'] as String?,
        excludeVoucherNumber: _currentVoucher?['voucher_number'] as String?);
    if (dupNote == null || !mounted) return;
    setState(() => _saving = true);
    SavingOverlay.show(context, label: post ? 'Posting…' : 'Saving…');
    try {
      final client = Supabase.instance.client;
      final total = validLines.fold<double>(0, (s, l) => s + (double.tryParse(l.amtCtrl.text) ?? 0));
      final newStatus = post ? 'posted' : 'draft';
      final dateStr = DateFormat('yyyy-MM-dd').format(_voucherDate);
      if (_currentVoucher == null) {
        final yr = DateTime.now().year.toString();
        final ex = await client.from('crv_vouchers').select('voucher_number').eq('org_id', orgId!).like('voucher_number', '${await VoucherPrefix.of(orgId)}CRV-$yr-%');
        int mx = 0;
        for (final r in (ex as List)) { final n = int.tryParse((r['voucher_number'] as String? ?? '').split('-').last) ?? 0; if (n > mx) mx = n; }
        final vNum = '${await VoucherPrefix.of(orgId)}CRV-$yr-${(mx + 1).toString().padLeft(4, '0')}';
        final vid = 'crv_${DateTime.now().millisecondsSinceEpoch}';
        await client.from('crv_vouchers').insert({'id': vid, 'org_id': orgId, 'branch_id': bid, 'voucher_number': vNum, 'voucher_date': dateStr, 'cash_account_id': _cashAccountId, 'cash_account_name': _cashAccountName, 'status': newStatus, 'total_amount': total, 'created_by': userId, 'posted_by': post ? userId : null, 'posted_at': post ? DateTime.now().toUtc().toIso8601String() : null, 'posted_by_name': post ? userName : null, if (_handNote.isNotEmpty) 'notes': _handNote});
        for (var i = 0; i < validLines.length; i++) { final l = validLines[i]; await client.from('crv_voucher_lines').insert({'id': uniqueId('crvl'), 'voucher_id': vid, 'account_type': l.accountType, 'account_id': l.accountId, 'account_name': l.accountName, 'description': l.descCtrl.text.trim(), 'amount': double.tryParse(l.amtCtrl.text) ?? 0, 'line_order': i, if (l.sourceType != null) 'source_type': l.sourceType, if (l.sourceId != null) 'source_id': l.sourceId, if (l.receiptNo != null) 'receipt_no': l.receiptNo, if (l.manualRef != null) 'manual_ref': l.manualRef}); }
        final created = await client.from('crv_vouchers').select().eq('id', vid).single();
        setState(() { _currentVoucher = created; _status = newStatus; }); _logAudit('created', notes: 'Total: Rs. \${_total.toStringAsFixed(2)}  •  \${_lines.where((l) => l.accountId != null).length} lines  •  \$_cashAccountName');
        if (!post) _snack('Voucher $vNum saved');
      } else {
        final vid = _currentVoucher!['id'] as String;
        await client.from('crv_vouchers').update({'voucher_date': dateStr, 'cash_account_id': _cashAccountId, 'cash_account_name': _cashAccountName, 'status': newStatus, 'total_amount': total, 'posted_by': post ? userId : null, 'posted_at': post ? DateTime.now().toUtc().toIso8601String() : null, 'posted_by_name': post ? userName : null, if (_handNote.isNotEmpty) 'notes': _handNote}).eq('id', vid);
        await client.from('crv_voucher_lines').delete().eq('voucher_id', vid);
        for (var i = 0; i < validLines.length; i++) { final l = validLines[i]; await client.from('crv_voucher_lines').insert({'id': uniqueId('crvl'), 'voucher_id': vid, 'account_type': l.accountType, 'account_id': l.accountId, 'account_name': l.accountName, 'description': l.descCtrl.text.trim(), 'amount': double.tryParse(l.amtCtrl.text) ?? 0, 'line_order': i, if (l.sourceType != null) 'source_type': l.sourceType, if (l.sourceId != null) 'source_id': l.sourceId, if (l.receiptNo != null) 'receipt_no': l.receiptNo, if (l.manualRef != null) 'manual_ref': l.manualRef}); }
        setState(() { _status = newStatus; _currentVoucher = {..._currentVoucher!, 'status': newStatus}; }); if (post) _logAudit('posted', notes: 'Total: Rs. \${_total.toStringAsFixed(2)}  •  \${_lines.where((l) => l.accountId != null).length} lines');
        if (!post) _snack('Saved');
      }
      if (dupNote.isNotEmpty) {
        _logAudit('duplicate_reference', notes: dupNote);
        if (_currentVoucher != null) {
          linkDuplicateRefEvent(_currentVoucher!['id'] as String, _currentVoucher!['voucher_number'] as String?);
        }
      }
      if (post && orgId != null) {
        // Post the GL through the ATOMIC, balance-guarded server function
        // post_crv (single transaction: deletes any prior GL, writes the entry
        // + every line, RAISES if debits != credits). If it raises, revert the
        // voucher to draft so we NEVER show "posted ✓" for a receipt that never
        // hit the ledger — the exact silent-cash-loss the old swallowed
        // client-side poster allowed.
        final vid = _currentVoucher!['id'] as String;
        try {
          await client.rpc('post_crv', params: {'p_voucher_id': vid});
        } catch (glErr) {
          await client.from('crv_vouchers').update({'status': 'draft', 'posted_by': null, 'posted_at': null, 'posted_by_name': null}).eq('id', vid);
          setState(() { _status = 'draft'; _currentVoucher = {..._currentVoucher!, 'status': 'draft'}; });
          rethrow;
        }
        _snack('Voucher ${_currentVoucher!['voucher_number'] ?? ''} posted ✓');
      }
      await _loadVouchers();
      _loadPendingCount();
    } catch (e) { _snack(friendlyError('That did not save', e)); }
    SavingOverlay.hide();
    setState(() => _saving = false);
  }



  Future<void> _delete() async {
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(title: const Text('Delete Voucher?'), content: const Text('This will reverse its GL posting and cannot be undone.'), actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')), ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Delete'), style: ElevatedButton.styleFrom(backgroundColor: Colors.red))]));
    if (ok != true) return;
    try {
      if (_currentVoucher != null) {
        final client = Supabase.instance.client;
        final vid = _currentVoucher!['id'] as String;
        final orgId = _orgId;
        // Reverse the GL first so deleting the voucher unwinds its Cash/AR
        // posting (otherwise the journal entry is orphaned and keeps affecting
        // Cash in Hand).
        if (orgId != null) {
          final prior = await client.from('journal_entries').select('id')
              .eq('org_id', orgId).eq('reference_type', 'crv').eq('reference_id', vid);
          for (final e in (prior as List)) {
            await client.from('journal_lines').delete().eq('entry_id', e['id'] as String);
          }
          await client.from('journal_entries').delete()
              .eq('org_id', orgId).eq('reference_type', 'crv').eq('reference_id', vid);
          await client.from('journal_lines').delete().eq('entry_id', 'je_crv_' + vid);
          await client.from('journal_entries').delete().eq('id', 'je_crv_' + vid);
        }
        await client.from('crv_voucher_lines').delete().eq('voucher_id', vid);
        await client.from('crv_vouchers').delete().eq('id', vid);
        _snack('Deleted & GL reversed');
        _newVoucher();
        await _loadVouchers();
      }
    } catch (e) { _snack(friendlyError('That did not save', e)); }
  }

  Future<void> _loadAudit(String voucherId) async {
    try {
      final rows = await Supabase.instance.client.from('crv_audit_trail').select().eq('voucher_id', voucherId).order('performed_at');
      if (mounted) setState(() => _auditTrail = List<Map<String, dynamic>>.from(rows));
    } catch (_) {}
  }

  Future<void> _logAudit(String action, {String? notes}) async {
    if (_currentVoucher == null) return;
    final userId = ref.read(currentUserProvider)?.id;
    final userName = ref.read(currentUserProvider)?.name ?? '';
    try {
      await Supabase.instance.client.from('crv_audit_trail').insert({
        'id': uniqueId('aud'),
        'voucher_id': _currentVoucher!['id'] as String,
        'action': action,
        'performed_by': userId,
        'performed_by_name': userName,
        'performed_at': DateTime.now().toUtc().toIso8601String(),
        'notes': notes,
      });
      await _loadAudit(_currentVoucher!['id'] as String);
    } catch (_) { /* the history note is best-effort; never interrupt the user */ }
  }

  void _showAuditTrail() {
    showDialog(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Audit Trail'),
      content: SizedBox(width: isNarrowWidth(context) ? double.maxFinite : 420, child: _auditTrail.isEmpty
          ? const Padding(padding: EdgeInsets.symmetric(vertical: 8), child: Text('No audit records yet.', style: TextStyle(color: AppTheme.textSecondary)))
          : ListView.separated(
              shrinkWrap: true,
              itemCount: _auditTrail.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (_, i) {
                final e = _auditTrail[i];
                final raw = e['performed_at'] as String? ?? '';
                final at = raw.length >= 16 ? raw.substring(0, 16).replaceAll('T', ' ') : raw;
                final who = e['performed_by_name'] as String? ?? 'Unknown';
                return ListTile(
                  dense: true,
                  leading: Icon(_auditIcon(e['action'] as String? ?? ''), size: 18, color: _auditColor(e['action'] as String? ?? '')),
                  title: Text((e['action'] as String? ?? '').toUpperCase(), style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                  subtitle: Text('$who  •  $at', style: const TextStyle(fontSize: 11)),
                );
              },
            )),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
    ));
  }

  IconData _auditIcon(String action) {
    if (action == 'created') return Icons.add_circle_outline;
    if (action == 'posted') return Icons.lock_outline;
    if (action == 'unlocked') return Icons.lock_open_outlined;
    return Icons.info_outline;
  }

  Color _auditColor(String action) {
    if (action == 'created') return Colors.blue;
    if (action == 'posted') return Colors.green;
    if (action == 'unlocked') return Colors.orange;
    return Colors.grey;
  }

    Future<void> _unlockVoucher() async {
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Unlock Voucher?'),
      content: const Text('This will set the voucher back to Draft and allow editing.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Unlock'), style: ElevatedButton.styleFrom(backgroundColor: Colors.orange)),
      ],
    ));
    if (ok != true || !mounted) return;
    try {
      await Supabase.instance.client.from('crv_vouchers').update({'status': 'draft'}).eq('id', _currentVoucher!['id'] as String);
      setState(() { _status = 'draft'; _currentVoucher = {..._currentVoucher!, 'status': 'draft'}; }); _logAudit('unlocked', notes: 'Voucher reopened for editing');
      _snack('Voucher unlocked for editing');
    } catch (e) { _snack(friendlyError('That did not save', e)); }
  }

  // JV-style print (shared with the other cash voucher): org + title, meta,
  // striped grid, total, amount in words, signature footprints.
  // ── Go Paperless · Pending collections · receipts ───────────────────────
  Future<void> _loadPaperless() async {
    final orgId = _orgId;
    if (orgId == null) { await Future.delayed(const Duration(milliseconds: 500)); if (mounted) _loadPaperless(); return; }
    try {
      final r = await Supabase.instance.client.from('app_config').select('value').eq('org_id', orgId).eq('key', 'org.go_paperless').maybeSingle();
      if (mounted) setState(() => _paperless = (r?['value'] as String?) == 'true');
    } catch (_) {}
  }

  Set<String> get _addedKeys => {for (final l in _lines) if (l.sourceType != null && l.sourceId != null) '${l.sourceType}:${l.sourceId}'};

  Future<void> _loadPendingCount() async {
    final orgId = _orgId;
    if (orgId == null) return;
    final n = await PendingCollectionsSheet.counts(orgId, exclude: _addedKeys, approvalOn: _appr.on);
    if (mounted) setState(() { _pendingCount = n.total; _readyCount = n.ready; });
  }

  Future<void> _loadApproval() async {
    final orgId = _orgId;
    if (orgId == null) { await Future.delayed(const Duration(milliseconds: 500)); if (mounted) _loadApproval(); return; }
    final st = await CollectionApprovalState.load(orgId);
    if (mounted) setState(() => _appr = st);
    await _loadPendingCount();
    if (st.on && (st.isApprover || st.canManage)) {
      final a = await PendingCollectionsSheet.countAwaiting(orgId);
      if (mounted) setState(() => _awaitingCount = a);
    }
  }

  Future<void> _openApprovals() async {
    final orgId = _orgId;
    if (orgId == null) return;
    final label = {for (final c in _customerList) '${c['id']}': _customerLabelOf(c)};
    await PendingCollectionsSheet.showApprovals(context, orgId: orgId, customerLabel: label, approval: _appr);
    if (mounted) _loadApproval();
  }

  String _customerLabelOf(Map<String, dynamic> c) => '${c['code'] != null ? '${c['code']} — ' : ''}${c['shop_name'] ?? ''}';

  Future<void> _pullFromPending() async {
    final orgId = _orgId;
    if (orgId == null || _isLocked) return;
    final label = {for (final c in _customerList) '${c['id']}': _customerLabelOf(c)};
    final pick = await PendingCollectionsSheet.show(context, orgId: orgId, exclude: _addedKeys, customerLabel: label, approvalOn: _appr.on);
    if (pick == null || pick.rows.isEmpty || !mounted) return;
    setState(() {
      // the empty starter line goes; real lines stay
      _lines.removeWhere((l) {
        final empty = l.accountId == null && l.amtCtrl.text.trim().isEmpty && l.descCtrl.text.trim().isEmpty;
        if (empty) l.dispose();
        return empty;
      });
      for (final r in pick.rows) {
        final l = _VLine();
        l.accountType = 'customer';
        l.accountId = r.customerId;
        l.accountName = label[r.customerId] ?? (r.customerName.isNotEmpty ? r.customerName : r.customerId);
        l.descCtrl.text = collectionLineDescription(receiptNo: r.receiptNo, manualRef: r.manualRef, collectedBy: r.collectedByName, mode: r.mode, bankRef: r.bankRef);
        l.amtCtrl.text = r.amount.toStringAsFixed(2);
        l.sourceType = r.sourceType;
        l.sourceId = r.sourceId;
        l.receiptNo = r.receiptNo.isEmpty ? null : r.receiptNo;
        l.manualRef = r.manualRef.isEmpty ? null : r.manualRef;
        _lines.add(l);
      }
      if (pick.note.isNotEmpty) _handNote = _handNote.isEmpty ? pick.note : '$_handNote ${pick.note}';
    });
    _refreshTotal();
    _loadPendingCount();
    _snack('${pick.rows.length} line${pick.rows.length == 1 ? '' : 's'} added from Pending');
  }

  Future<void> _recordCollection() async {
    final orgId = _orgId;
    final u = ref.read(currentUserProvider);
    if (orgId == null || u == null) return;
    final customers = [for (final c in _customerList) {'id': c['id'], 'label': _customerLabelOf(c), 'phone': c['phone']}];
    final res = await RecordCollectionDialog.show(context, RecordCollectionDialog(
      orgId: orgId, branchId: _branchId, userId: u.id, userName: u.name,
      paperless: _paperless, customers: customers, cashAccounts: _cashAccounts,
      approvalOn: _appr.on, canSelfApprove: _appr.canSelfApprove,
    ));
    if (res == null || !mounted) return;
    if (res.warning != null) {
      _snack(res.warning!);
    } else if (res.sentForApproval) {
      await showSentForApproval(context, res);
    } else if (res.voucherNumber != null) {
      _snack('Saved and posted ${res.voucherNumber}');
    } else {
      _snack('Saved${res.receiptNo.isNotEmpty ? ' · ${res.receiptNo}' : ''} — waiting in Pending collections');
    }
    _loadPendingCount();
    if (res.voucherNumber != null || res.warning != null) await _loadVouchers();
  }

  /// Receipt of one CRV line, for the customer: share on WhatsApp or print / save as PDF.
  Future<void> _lineMenu(int i, String action) async {
    final v = _currentVoucher;
    if (v == null || i >= _lines.length) return;
    final l = _lines[i];
    final vNo = '${v['voucher_number'] ?? ''}';
    final hasNo = (l.receiptNo ?? '').isNotEmpty;
    final no = hasNo ? l.receiptNo! : '$vNo / ${i + 1}';
    final amt = double.tryParse(l.amtCtrl.text) ?? 0;
    final reference = hasNo ? (l.manualRef ?? '') : l.descCtrl.text.trim();
    final orgName = ref.read(currentUserProvider)?.orgName ?? '';
    final orgId = _orgId;
    final branchName = (ref.read(selectedBranchProvider)?['name'] as String?) ?? '';
    // Payment mode, bank details and the attachment live on the office collection (when there is one).
    var payMode = 'cash', bankRef = '', proofUrl = '', receivedBy = '', proofIsPdf = false;
    if (l.sourceType == 'office' && l.sourceId != null) {
      try {
        final c = Supabase.instance.client;
        final o = await c.from('office_collections').select('mode, bank_ref, proof_path, created_by_name').eq('id', l.sourceId!).maybeSingle();
        payMode = '${o?['mode'] ?? 'cash'}';
        bankRef = '${o?['bank_ref'] ?? ''}';
        receivedBy = '${o?['created_by_name'] ?? ''}';
        final pp = '${o?['proof_path'] ?? ''}';
        if (pp.isNotEmpty) {
          proofUrl = await c.storage.from('collection-proofs').createSignedUrl(pp, 3600);
          proofIsPdf = pp.toLowerCase().endsWith('.pdf');
        }
      } catch (_) {}
    } else if (l.sourceType == 'visit' && l.sourceId != null) {
      try {
        final o = await Supabase.instance.client.from('visits').select('user_name').eq('id', l.sourceId!).maybeSingle();
        receivedBy = '${o?['user_name'] ?? ''}';
      } catch (_) {}
    }
    final bankDetails = payMode == 'cash' ? '' : '${payMode == 'cheque' ? 'Cheque' : 'Bank transfer'}${bankRef.isEmpty ? '' : ' · $bankRef'}';
    if (action == 'whatsapp') {
      final cust = _customerList.firstWhere((c) => '${c['id']}' == l.accountId, orElse: () => <String, dynamic>{});
      shareOnWhatsApp(
        paymentReceiptText(orgName: orgName, receiptNo: no, date: _voucherDate, customer: l.accountName, amount: amt, reference: reference, receivedIn: _cashAccountName, bankDetails: bankDetails, receivedBy: receivedBy),
        phone: '${cust['phone'] ?? ''}',
      );
    } else {
      await openPaymentReceiptPrint(
        orgName: orgName, branchName: branchName, receiptNo: no, date: _voucherDate, customer: l.accountName, amount: amt,
        reference: reference, receivedIn: _cashAccountName, voucherNo: vNo,
        bankDetails: bankDetails, proofUrl: proofUrl, proofIsPdf: proofIsPdf, receivedBy: receivedBy,
        orgId: orgId ?? '', voucherId: '${v['id']}', lineKey: hasNo ? l.receiptNo! : '${i + 1}', status: _status,
        printedBy: ref.read(currentUserProvider)?.name ?? '',
      );
    }
  }

  void _print() {
    if (_currentVoucher == null) { _snack('Save the voucher first'); return; }
    final v = _currentVoucher!;
    final lines = _lines.where((l) => l.accountId != null && (double.tryParse(l.amtCtrl.text) ?? 0) != 0).toList();
    String when(dynamic iso) {
      final d = DateTime.tryParse('${iso ?? ''}');
      return d == null ? '' : DateFormat(orgTime('d MMM yyyy, HH:mm')).format(d.toLocal());
    }
    String preparedBy = '', preparedAt = '';
    for (final e in _auditTrail) {
      if ((e['action'] as String? ?? '') == 'created') {
        preparedBy = (e['performed_by_name'] as String? ?? '').trim();
        preparedAt = when(e['performed_at']);
        break;
      }
    }
    if (preparedAt.isEmpty) preparedAt = when(v['created_at']);
    final postedBy = (v['posted_by_name'] as String? ?? '').trim();
    final posted = _status == 'posted' || v['posted_at'] != null;
    openCashVoucherPrint(
      title: 'Cash Receipt Voucher',
      voucherNo: '${v['voucher_number'] ?? ''}',
      date: _voucherDate,
      cashLabel: 'Received in',
      cashAccount: _cashAccountName,
      status: _status,
      partyHeader: 'Received from (Account / Party)',
      orgName: ref.read(currentUserProvider)?.orgName ?? '',
      branchName: (ref.read(selectedBranchProvider)?['name'] as String?) ?? '',
      lines: [for (final l in lines) CashVoucherLine(l.accountName, l.descCtrl.text.trim(), double.tryParse(l.amtCtrl.text) ?? 0)],
      footprints: [
        // Same person saved and posted it: one block, not two identical ones.
        if (posted && postedBy.isNotEmpty &&
            (postedBy.toLowerCase() == preparedBy.toLowerCase() ||
             // no 'created' history entry: compare the stored user ids instead
             (preparedBy.isEmpty && v['created_by'] != null && v['created_by'] == v['posted_by'])))
          CashVoucherFootprint('Prepared & posted by', postedBy, when: when(v['posted_at']))
        else ...[
          CashVoucherFootprint('Prepared by', preparedBy, when: preparedAt),
          posted
              ? CashVoucherFootprint('Posted by', postedBy.isEmpty ? '—' : postedBy, when: when(v['posted_at']))
              : const CashVoucherFootprint('Posted by', '', when: 'not posted yet', done: false),
        ],
        const CashVoucherFootprint('Approved by', '', done: false),
        const CashVoucherFootprint("Depositor's signature", '', done: false),
      ],
    );
  }

  Widget _drawerWrap(bool narrow, Widget w) => narrow ? Expanded(child: w) : w;

  @override
  Widget build(BuildContext context) {
    // Branch toggle: reload the list scoped to the new branch and start fresh
    // so a stale voucher from the previous branch is never edited/posted.
    ref.listen(selectedBranchProvider, (prev, next) {
      if (prev?['id'] != next?['id']) {
        _newVoucher();
        _loadVouchers();
      }
    });
    final filtered = _vouchers.where((v) => matchesQuery('${v['voucher_number'] ?? ''} ${v['cash_account_name'] ?? ''}', _listSearch)).toList();
    final cashFiltered = _cashAccSearch.isEmpty ? _cashAccounts : _cashAccounts.where((a) => (a['label'] as String).toLowerCase().contains(_cashAccSearch.toLowerCase())).toList();

    final narrow = isNarrowWidth(context);
    return Container(color: AppTheme.background, child: Row(children: [
      // ── DRAWER ─────────────────────────────────────────────────
      if (!narrow || _mobileList) _drawerWrap(narrow, AnimatedContainer(duration: const Duration(milliseconds: 200), width: narrow ? null : (_drawerOpen ? 260 : 36), decoration: const BoxDecoration(color: Colors.white, border: Border(right: BorderSide(color: AppTheme.border))), child: Column(children: [
        InkWell(onTap: () => setState(() => _drawerOpen = !_drawerOpen), child: Container(height: 44, padding: const EdgeInsets.symmetric(horizontal: 8), child: Row(children: [Icon(_drawerOpen ? Icons.chevron_left : Icons.chevron_right, size: 18, color: AppTheme.textSecondary), if (_drawerOpen) ...[const SizedBox(width: 6), const Expanded(child: Text('Vouchers', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700))), ElevatedButton.icon(icon: const Icon(Icons.add, size: 13), label: const Text('New', style: TextStyle(fontSize: 11)), style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4), minimumSize: Size.zero), onPressed: _newVoucher)]]))),
        if (_drawerOpen || narrow) ...[
          Padding(padding: const EdgeInsets.fromLTRB(8, 4, 8, 4), child: TextField(decoration: const InputDecoration(hintText: 'Search...', prefixIcon: Icon(Icons.search, size: 14), isDense: true, contentPadding: EdgeInsets.symmetric(vertical: 5, horizontal: 8)), onChanged: (v) => setState(() => _listSearch = v))),
          Expanded(child: _loadingList ? const Center(child: BrandSpinner()) : filtered.isEmpty ? const Center(child: BranchEmptyHint('No vouchers', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))) : VoucherSortedList(items: filtered, builder: (vsRows) => ListView.builder(itemCount: vsRows.length, itemBuilder: (_, i) {
            final v = vsRows[i]; final sel = _currentVoucher?['id'] == v['id']; final posted = v['status'] == 'posted';
            return GestureDetector(onSecondaryTapDown: (d) => _showCtxMenu(d.globalPosition, v), child: InkWell(onTap: () => _loadVoucher(v), child: Container(color: sel ? AppTheme.primary.withOpacity(0.07) : null, padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [Expanded(child: Text(v['voucher_number'] as String? ?? 'Draft', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: sel ? AppTheme.primary : AppTheme.textPrimary))), Container(padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1), decoration: BoxDecoration(color: (posted ? Colors.green : Colors.orange).withOpacity(0.1), borderRadius: BorderRadius.circular(3)), child: Text(posted ? 'Posted' : 'Draft', style: TextStyle(fontSize: 9, color: posted ? Colors.green : Colors.orange, fontWeight: FontWeight.w700)))]),
              Text(v['cash_account_name'] as String? ?? '', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary), overflow: TextOverflow.ellipsis),
              Text('Rs. ${money(v['total_amount'] as num?)}', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: sel ? AppTheme.primary : AppTheme.textPrimary)),
            ]))));
          }))),
        ],
      ]))),
      // ── MAIN AREA ───────────────────────────────────────────────
      if (!narrow || !_mobileList) Expanded(child: Column(children: [
        // Top bar
        Container(color: Colors.white, padding: const EdgeInsets.fromLTRB(16, 10, 16, 10), decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border))), child: Row(children: [
          if (narrow) IconButton(icon: const Icon(Icons.arrow_back), tooltip: 'Vouchers', visualDensity: VisualDensity.compact, onPressed: () => setState(() => _mobileList = true)) else const Icon(Icons.receipt_long_outlined, color: AppTheme.primary),
          const SizedBox(width: 10),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(_currentVoucher?['voucher_number'] as String? ?? 'New Voucher', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
            Row(children: [Container(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1), decoration: BoxDecoration(color: (_isLocked ? Colors.green : Colors.orange).withOpacity(0.1), borderRadius: BorderRadius.circular(4)), child: Text(_isLocked ? '🔒 Posted & Locked' : '✏️ Draft', style: TextStyle(fontSize: 11, color: _isLocked ? Colors.green : Colors.orange, fontWeight: FontWeight.w600)))]),
          ])),
          if (!narrow && _appr.on && (_appr.isApprover || _appr.canManage)) Padding(padding: const EdgeInsets.only(right: 6), child: OutlinedButton.icon(icon: const Icon(Icons.fact_check_outlined, size: 15), label: Text('Approvals ($_awaitingCount)', style: const TextStyle(fontSize: 12)), onPressed: _openApprovals, style: OutlinedButton.styleFrom(foregroundColor: const Color(0xFFB45309), side: const BorderSide(color: Color(0xFFB45309)), padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8)))),
          if (!narrow) OutlinedButton.icon(icon: const Icon(Icons.add_card_outlined, size: 15), label: const Text('Record collection', style: TextStyle(fontSize: 12)), onPressed: _recordCollection, style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8))),
          const SizedBox(width: 6),
          if (_currentVoucher != null && !narrow) IconButton(icon: const Icon(Icons.history_outlined, size: 20), onPressed: _showAuditTrail, tooltip: 'Audit Trail'),
          if (_currentVoucher != null && !narrow) IconButton(icon: const Icon(Icons.print_outlined, size: 20), onPressed: _print, tooltip: 'Print'),
          if (_currentVoucher != null && !narrow) IconButton(icon: const Icon(Icons.delete_outline, size: 20, color: Colors.red), onPressed: _delete, tooltip: 'Delete'),
          if (narrow) PopupMenuButton<String>(
            padding: EdgeInsets.zero, icon: const Icon(Icons.more_vert, size: 20),
            onSelected: (a) { if (a == 'audit') { _showAuditTrail(); } else if (a == 'print') { _print(); } else if (a == 'delete') { _delete(); } else if (a == 'record') { _recordCollection(); } else if (a == 'appr') { _openApprovals(); } else if (a == 'x') {} },
            itemBuilder: (_) => [
            if (!_isLocked) const PopupMenuItem(value: 'record', child: Text('Record collection')),
            if (_appr.on && (_appr.isApprover || _appr.canManage)) PopupMenuItem(value: 'appr', child: Text('Approvals ($_awaitingCount)')),
              if (_currentVoucher != null) const PopupMenuItem(value: 'audit', child: Text('Audit trail')),
              if (_currentVoucher != null) const PopupMenuItem(value: 'print', child: Text('Print')),
              if (_currentVoucher != null) const PopupMenuItem(value: 'delete', child: Text('Delete', style: TextStyle(color: Colors.red))),
            ],
          ),
          const SizedBox(width: 8),
          if (!_isLocked) ElevatedButton.icon(
            icon: _saving ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)) : const Icon(Icons.check_circle_outline, size: 16),
            label: const Text('Post'),
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10)),
            onPressed: _saving ? null : () => _save(post: true),
          ),
          if (_isLocked) Row(mainAxisSize: MainAxisSize.min, children: [
            if (!narrow) Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8), decoration: BoxDecoration(color: Colors.green.withOpacity(0.1), borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.green.withOpacity(0.3))), child: const Row(children: [Icon(Icons.lock, size: 14, color: Colors.green), SizedBox(width: 4), Text('Posted', style: TextStyle(color: Colors.green, fontWeight: FontWeight.w700, fontSize: 13))])),
            const SizedBox(width: 8),
            OutlinedButton.icon(icon: const Icon(Icons.lock_open_outlined, size: 14), label: const Text('Unlock', style: TextStyle(fontSize: 12)), onPressed: _unlockVoucher, style: OutlinedButton.styleFrom(foregroundColor: Colors.orange, side: const BorderSide(color: Colors.orange), padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8))),
          ]),
        ])),
        // Header fields
        Container(color: Colors.white, padding: const EdgeInsets.fromLTRB(16, 10, 16, 10), decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border))), child: voucherHeaderLayout(narrow, [
          SizedBox(width: 140, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [const Text('Voucher No.', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)), const SizedBox(height: 3), Text(_currentVoucher?['voucher_number'] as String? ?? '(auto)', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppTheme.primary))])),
          const SizedBox(width: 12),
          SizedBox(width: 150, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [const Text('Voucher Date *', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)), const SizedBox(height: 3), InkWell(onTap: _isLocked ? null : () async { final p = await showDatePicker(context: context, initialDate: _voucherDate, firstDate: DateTime(2020), lastDate: DateTime(2100)); if (p != null) setState(() { _voucherDate = p; _voucherDateCtrl.text = DateFormat('dd MMM yyyy').format(p); }); }, child: Container(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8), decoration: BoxDecoration(border: Border.all(color: const Color(0xFFBDBDBD)), borderRadius: BorderRadius.circular(4)), child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [Text(DateFormat('dd MMM yyyy').format(_voucherDate), style: const TextStyle(fontSize: 13)), const Icon(Icons.calendar_today, size: 13, color: AppTheme.textSecondary)])))])),
          const SizedBox(width: 12),
          // Cash Account with proper dropdown
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Cash Account *', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
            const SizedBox(height: 3),
            if (!_isLocked) _SearchableDropdown(
              value: _cashAccountName,
              hint: 'Select cash account (BANK / CASH IN HAND)',
              items: _cashAccounts,
              onSelect: (a) => setState(() { _cashAccountId = a['id'] as String; _cashAccountName = a['label'] as String; }),
            )
            else Text(_cashAccountName, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          ])),
        ])),
        // Table header
        if (!narrow) Container(color: const Color(0xFFF8F9FA), padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7), child: Row(children: const [
          SizedBox(width: 28),
          Expanded(flex: 4, child: Text('Account / Party', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.textSecondary))),
          SizedBox(width: 8),
          Expanded(flex: 3, child: Text('Description', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.textSecondary))),
          SizedBox(width: 8),
          SizedBox(width: 130, child: Text('Amount (Rs.)', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.textSecondary), textAlign: TextAlign.right)),
          SizedBox(width: 56),
        ])),
        if (!narrow) const Divider(height: 1),
        // Lines
        Expanded(child: _loadingMaster
          ? const Center(child: Column(mainAxisSize: MainAxisSize.min, children: [BrandSpinner(), SizedBox(height: 12), Text('Loading accounts...', style: TextStyle(color: AppTheme.textSecondary))]))
          : ListView.separated(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 60),
              itemCount: _lines.length,
              separatorBuilder: (_, __) => const SizedBox(height: 4),
              itemBuilder: (_, i) => _LineWidget(
                key: ValueKey('line_${_lines[i].id}'),
                line: _lines[i], lineNum: i + 1,
                allAccounts: _allAccounts, filterFn: _filterAccounts,
                locked: _isLocked,
                showMenu: _currentVoucher != null && _lines[i].accountId != null && _lines[i].accountType == 'customer',
                onMenu: (a) => _lineMenu(i, a),
                autoFocus: _lines[i].id == _pendingFocusId,
                onRemove: () => _removeLine(i),
                onNextLine: i == _lines.length - 1 ? _addLine : () {},
                onChanged: () { setState(() {}); _refreshTotal(); },
                onAmountChanged: _refreshTotal,
              ),
            )),
        // Footer
        Container(decoration: const BoxDecoration(color: Colors.white, border: Border(top: BorderSide(color: AppTheme.border))), padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10), child: rowOrWrap(narrow, [
          if (!_isLocked) TextButton.icon(icon: const Icon(Icons.add, size: 15), label: const Text('Add Line'), onPressed: _addLine),
          if (!_isLocked) Padding(padding: const EdgeInsets.only(left: 6), child: OutlinedButton.icon(icon: const Icon(Icons.download_outlined, size: 15), label: Text(_appr.on ? 'Pull from Pending ($_pendingCount · $_readyCount ready)' : 'Pull from Pending ($_pendingCount)'), onPressed: _pullFromPending, style: OutlinedButton.styleFrom(foregroundColor: AppTheme.primary, side: const BorderSide(color: AppTheme.primary)))),
          const Spacer(),
          Text('${_lines.where((l) => l.accountId != null).length} lines', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
          const SizedBox(width: 16),
          const Text('Total:', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          const SizedBox(width: 10),
          ValueListenableBuilder<double>(
            valueListenable: _totalVN,
            builder: (_, v, __) => Text('Rs. ${money(v)}',
                style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: AppTheme.primary)),
          ),
        ])),
      ])),
    ]));
  }
}

// ── Searchable dropdown (proper overlay) ────────────────────────────────────
class _SearchableDropdown extends StatefulWidget {
  final String value, hint;
  final List<Map<String, dynamic>> items;
  final ValueChanged<Map<String, dynamic>> onSelect;
  const _SearchableDropdown({required this.value, required this.hint, required this.items, required this.onSelect});
  @override State<_SearchableDropdown> createState() => _SearchableDropdownState();
}

class _SearchableDropdownState extends State<_SearchableDropdown> {
  bool _open = false;
  String _q = '';

  List<Map<String, dynamic>> get _filtered => _q.isEmpty ? widget.items : widget.items.where((a) => (a['label'] as String).toLowerCase().contains(_q.toLowerCase())).toList();

  @override Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    InkWell(onTap: () => setState(() => _open = !_open), child: Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8), decoration: BoxDecoration(border: Border.all(color: _open ? AppTheme.primary : AppTheme.border), borderRadius: BorderRadius.circular(6)), child: Row(children: [Expanded(child: Text(widget.value.isNotEmpty ? widget.value : widget.hint, style: TextStyle(fontSize: 13, color: widget.value.isEmpty ? Colors.grey : AppTheme.textPrimary), overflow: TextOverflow.ellipsis)), Icon(_open ? Icons.expand_less : Icons.expand_more, size: 16, color: AppTheme.textSecondary)]))),
    if (_open) Container(margin: const EdgeInsets.only(top: 2), constraints: const BoxConstraints(maxHeight: 220), decoration: BoxDecoration(color: Colors.white, border: Border.all(color: AppTheme.border), borderRadius: BorderRadius.circular(6), boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.1), blurRadius: 8, offset: const Offset(0, 4))]), child: Column(children: [
      Padding(padding: const EdgeInsets.all(8), child: TextField(autofocus: true, decoration: const InputDecoration(hintText: 'Search...', isDense: true, prefixIcon: Icon(Icons.search, size: 14), contentPadding: EdgeInsets.symmetric(vertical: 6, horizontal: 8)), onChanged: (v) => setState(() => _q = v))),
      Expanded(child: _filtered.isEmpty ? const Center(child: Text('No results', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))) : ListView(children: _filtered.map((a) => InkWell(onTap: () { widget.onSelect(a); setState(() { _open = false; _q = ''; }); }, child: Padding(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7), child: Row(children: [Container(padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1), decoration: BoxDecoration(color: AppTheme.primary.withOpacity(0.08), borderRadius: BorderRadius.circular(3)), child: Text(a['type'] as String? ?? '', style: const TextStyle(fontSize: 9, color: AppTheme.primary, fontWeight: FontWeight.w700))), const SizedBox(width: 6), Explained(child: Tooltip(message: a['label'] as String, waitDuration: const Duration(milliseconds: 400), child: Text(a['label'] as String, style: const TextStyle(fontSize: 12), softWrap: true, maxLines: 2, overflow: TextOverflow.ellipsis)))])))).toList())),
    ])),
  ]);
}

class Explained extends StatelessWidget {
  final Widget child;
  const Explained({super.key, required this.child});
  @override Widget build(BuildContext context) => Expanded(child: child);
}

// ── Line model ───────────────────────────────────────────────────────────────
class _VLine {
  final String id = uniqueId('vl');
  String? accountId; String accountName = ''; String accountType = 'coa';
  String? sourceType, sourceId, receiptNo, manualRef; // set when the line came from Pending collections
  final TextEditingController descCtrl = TextEditingController();
  final TextEditingController amtCtrl = TextEditingController();
  void dispose() { descCtrl.dispose(); amtCtrl.dispose(); }
}

// ── Line widget ──────────────────────────────────────────────────────────────
class _LineWidget extends StatefulWidget {
  final _VLine line; final int lineNum;
  final List<Map<String, dynamic>> allAccounts;
  final List<Map<String, dynamic>> Function(String) filterFn;
  final bool locked;
  final bool autoFocus;
  final VoidCallback onRemove, onNextLine, onChanged, onAmountChanged;
  final bool showMenu;
  final void Function(String)? onMenu;
  const _LineWidget({super.key, this.showMenu = false, this.onMenu, required this.line, required this.lineNum, required this.allAccounts, required this.filterFn, required this.locked, required this.onRemove, required this.onNextLine, required this.onChanged, required this.onAmountChanged, this.autoFocus = false});
  @override State<_LineWidget> createState() => _LineWidgetState();
}

class _LineWidgetState extends State<_LineWidget> {
  bool _showDrop = false;
  String _q = '';
  int _hl = 0; // keyboard-highlighted option index
  final _accFocus = FocusNode();
  final _descFocus = FocusNode();
  final _amtFocus = FocusNode();
  final _accCtrl = TextEditingController();
  final _dropScroll = ScrollController();

  @override void initState() { super.initState(); _accCtrl.text = widget.line.accountName; _accFocus.addListener(() { if (!_accFocus.hasFocus) Future.delayed(const Duration(milliseconds: 160), () { if (mounted && !_accFocus.hasFocus) setState(() => _showDrop = false); }); }); if (widget.autoFocus) WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _accFocus.requestFocus(); }); }
  @override void dispose() { _accFocus.dispose(); _descFocus.dispose(); _amtFocus.dispose(); _accCtrl.dispose(); _dropScroll.dispose(); super.dispose(); }

  void _scrollToHl() {
    if (!_dropScroll.hasClients) return;
    const itemH = 32.0;
    final target = (_hl * itemH - 64).clamp(0.0, _dropScroll.position.maxScrollExtent).toDouble();
    _dropScroll.jumpTo(target);
  }

  // Arrow keys move the highlight, Enter selects (via onSubmitted), Escape
  // closes — handled at the Focus level so the TextField never sees arrows.
  KeyEventResult _onKey(FocusNode node, KeyEvent evt) {
    if (evt is! KeyDownEvent && evt is! KeyRepeatEvent) return KeyEventResult.ignored;
    final filtered = widget.filterFn(_q);
    if (!_showDrop) {
      if (evt.logicalKey == LogicalKeyboardKey.arrowDown) {
        setState(() { _showDrop = true; _hl = 0; });
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (evt.logicalKey == LogicalKeyboardKey.arrowDown) {
      if (filtered.isNotEmpty) { setState(() => _hl = (_hl + 1) % filtered.length); _scrollToHl(); }
      return KeyEventResult.handled;
    }
    if (evt.logicalKey == LogicalKeyboardKey.arrowUp) {
      if (filtered.isNotEmpty) { setState(() => _hl = (_hl - 1 + filtered.length) % filtered.length); _scrollToHl(); }
      return KeyEventResult.handled;
    }
    if (evt.logicalKey == LogicalKeyboardKey.escape) {
      setState(() => _showDrop = false);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _pick(Map<String, dynamic> a) {
    widget.line.accountId = a['id'] as String;
    widget.line.accountName = a['label'] as String;
    widget.line.accountType = a['type'] as String;
    _accCtrl.text = a['label'] as String;
    setState(() { _showDrop = false; _q = ''; });
    widget.onChanged();
    _descFocus.requestFocus();
  }

  @override Widget build(BuildContext context) {
    final filtered = widget.filterFn(_q);
    final narrow = isNarrowWidth(context);
    return Container(decoration: BoxDecoration(color: widget.locked ? Colors.grey.shade50 : Colors.white, borderRadius: BorderRadius.circular(6), border: Border.all(color: AppTheme.border.withOpacity(0.5))), padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6), child: voucherLineLayout(narrow, [
      SizedBox(width: 20, child: Center(child: Text('${widget.lineNum}', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)))),
      const SizedBox(width: 8),
      Expanded(flex: 4, child: Column(children: [
        Focus(
          onKeyEvent: _onKey,
          child: TextField(controller: _accCtrl, focusNode: _accFocus, enabled: !widget.locked,
            decoration: InputDecoration(hintText: 'Search account, supplier, customer...', isDense: true, contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7), suffixIcon: widget.line.accountId != null ? const Icon(Icons.check_circle, color: Colors.green, size: 14) : null),
            onChanged: (v) { setState(() { _q = v; _hl = 0; _showDrop = v.isNotEmpty || _accFocus.hasFocus; }); },
            onTap: () => setState(() { _showDrop = true; _hl = 0; }),
            onSubmitted: (_) { if (filtered.isNotEmpty) _pick(filtered[_hl.clamp(0, filtered.length - 1).toInt()]); },
          ),
        ),
        if (_showDrop && filtered.isNotEmpty) Container(constraints: const BoxConstraints(maxHeight: 160), margin: const EdgeInsets.only(top: 2), decoration: BoxDecoration(color: Colors.white, border: Border.all(color: AppTheme.border), borderRadius: BorderRadius.circular(6), boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.08), blurRadius: 6)]), child: ListView(controller: _dropScroll, shrinkWrap: true, children: [
          for (var oi = 0; oi < filtered.length; oi++)
            Builder(builder: (_) {
              final a = filtered[oi];
              final t = a['type'] as String;
              final c = t == 'supplier' ? Colors.blue : t == 'customer' ? Colors.purple : AppTheme.primary;
              final hl = oi == _hl;
              return MouseRegion(
                onEnter: (_) => setState(() => _hl = oi),
                child: InkWell(onTap: () => _pick(a), child: Container(
                  color: hl ? AppTheme.primary.withOpacity(0.08) : null,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  child: Row(children: [Container(padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1), decoration: BoxDecoration(color: c.withOpacity(0.1), borderRadius: BorderRadius.circular(3)), child: Text(a['sub'] as String? ?? t, style: TextStyle(fontSize: 9, color: c, fontWeight: FontWeight.w700))), const SizedBox(width: 6), Expanded(child: Tooltip(message: a['label'] as String, waitDuration: const Duration(milliseconds: 400), child: Text(a['label'] as String, style: TextStyle(fontSize: 12, fontWeight: hl ? FontWeight.w700 : FontWeight.w400), softWrap: true, maxLines: 2, overflow: TextOverflow.ellipsis)))]),
                )),
              );
            }),
        ])),
      ])),
      const SizedBox(width: 8),
      Expanded(flex: 3, child: TextField(controller: widget.line.descCtrl, focusNode: _descFocus, enabled: !widget.locked, decoration: const InputDecoration(hintText: 'Description', isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 7)), textInputAction: TextInputAction.next, onSubmitted: (_) => _amtFocus.requestFocus())),
      const SizedBox(width: 8),
      SizedBox(width: 130, child: TextField(
        controller: widget.line.amtCtrl, focusNode: _amtFocus, enabled: !widget.locked,
        textAlign: TextAlign.right,
        decoration: const InputDecoration(hintText: '0.00', isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 7), prefixText: 'Rs. ', prefixStyle: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
        onChanged: (_) => widget.onAmountChanged(),
        onSubmitted: (_) => widget.onNextLine(),
      )),
      const SizedBox(width: 4),
      SizedBox(width: 26, child: widget.showMenu
          ? PopupMenuButton<String>(
              tooltip: 'Receipt for the customer',
              padding: EdgeInsets.zero,
              icon: const Icon(Icons.more_vert, size: 16, color: AppTheme.textSecondary),
              onSelected: (a) => widget.onMenu?.call(a),
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'whatsapp', child: Row(children: [Icon(Icons.chat_outlined, size: 16), SizedBox(width: 8), Text('Share receipt (WhatsApp)', style: TextStyle(fontSize: 13))])),
                PopupMenuItem(value: 'print', child: Row(children: [Icon(Icons.print_outlined, size: 16), SizedBox(width: 8), Text('Print / PDF receipt', style: TextStyle(fontSize: 13))])),
              ],
            )
          : const SizedBox()),
      SizedBox(width: 26, child: widget.locked ? const SizedBox() : IconButton(icon: const Icon(Icons.close, size: 13), onPressed: widget.onRemove, color: Colors.red.shade300, padding: EdgeInsets.zero, visualDensity: VisualDensity.compact)),
    ]));
  }
}
