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
import '../../../core/search/text_search.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/layout/main_layout.dart';
import '../../auth/auth_controller.dart';
import '../../../core/pdf/cash_voucher_print.dart';
import '../../../core/pdf/payment_slip_print.dart';
import '../widgets/cpv_line_files.dart';
import '../widgets/advice_import_sheet.dart';
import '../../../core/utils/friendly_error.dart';
import '../../../core/layout/narrow_layout.dart';
import 'package:opstation_web/core/widgets/branch_empty_hint.dart';
import 'package:opstation_web/core/widgets/voucher_sort.dart';
import '../../../core/format/time_format.dart';
import '../services/voucher_prefix.dart';

class ErpPaymentVoucherScreen extends ConsumerStatefulWidget {
  const ErpPaymentVoucherScreen({super.key});
  @override ConsumerState<ErpPaymentVoucherScreen> createState() => _ErpPaymentVoucherScreenState();
}

class _ErpPaymentVoucherScreenState extends ConsumerState<ErpPaymentVoucherScreen> {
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
  // Total lives on a notifier so typing an amount rebuilds ONLY the total text,
  // not the whole voucher — keeps long vouchers fast.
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
  bool _paperless = false; // Admin Settings -> Go Paperless: files against each line
  OverlayEntry? _ctxOverlay;

  String? get _orgId => ref.read(currentUserProvider)?.orgId;
  String? get _branchId => ref.read(selectedBranchProvider)?['id'] as String?;
  bool get _isLocked => _status == 'posted';

  @override void initState() {
    super.initState();
    _voucherDate = DateTime.now(); _voucherDateCtrl.text = DateFormat('dd MMM yyyy').format(_voucherDate);
    WidgetsBinding.instance.addPostFrameCallback((_) { _loadMaster(); _loadPaperless(); _loadVouchersAndAutoSelect(); });
    _addLine();
  }
  @override void dispose() { _ctxOverlay?.remove(); _voucherDateCtrl.dispose(); _totalVN.dispose(); for (final l in _lines) {
    l.dispose();
  } super.dispose(); }

  Future<void> _loadPaperless() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final r = await Supabase.instance.client.from('app_config').select('value').eq('org_id', orgId).eq('key', 'org.go_paperless');
      if (mounted) setState(() => _paperless = (r as List).any((x) => x['value'] == 'true'));
    } catch (_) {}
  }

  /// Uploads each line's new files and removes the ones taken off. A failure keeps the file
  /// waiting (the voucher itself is already saved) and is reported at the end.
  Future<int> _syncFiles(String vid, String orgId, List<_VLine> lines, String? userId) async {
    final c = Supabase.instance.client; var failed = 0;
    final keep = lines.map((l) => l.attKey).toSet();
    try {
      final all = await c.from('cpv_line_files').select('id,att_key,path').eq('voucher_id', vid);
      final gone = (all as List).where((r) => !keep.contains(r['att_key'])).toList();
      if (gone.isNotEmpty) {
        await c.storage.from(kCpvBucket).remove([for (final r in gone) r['path'] as String]);
        await c.from('cpv_line_files').delete().inFilter('id', [for (final r in gone) r['id']]);
      }
    } catch (_) {}
    for (final l in lines) {
      final f = l.files;
      if (f.removed.isNotEmpty) {
        try {
          await c.storage.from(kCpvBucket).remove([for (final r in f.removed) r.path]);
          await c.from('cpv_line_files').delete().inFilter('id', [for (final r in f.removed) r.id]);
          f.removed.clear();
        } catch (_) { failed++; }
      }
      for (final p in List<CpvPendingFile>.from(f.pending)) {
        try {
          final row = await uploadCpvFile(c, orgId: orgId, voucherId: vid, attKey: l.attKey, f: p, userId: userId);
          await c.from('cpv_line_files').insert(row);
          f.pending.remove(p);
          f.saved.add(CpvSavedFile(row['id'] as String, row['path'] as String, row['file_name'] as String, row['mime'] as String));
        } catch (_) { failed++; }
      }
    }
    return failed;
  }

  Future<void> _printLine(_VLine l, int no) async {
    final v = _currentVoucher; if (v == null) { _snack('Save the voucher first'); return; }
    final atts = <SlipAttachment>[];
    for (final s in l.files.saved) {
      try { atts.add(SlipAttachment(await Supabase.instance.client.storage.from(kCpvBucket).createSignedUrl(s.path, 3600), s.name, s.isPdf)); } catch (_) {}
    }
    final pAt = DateTime.tryParse('${v['posted_at'] ?? ''}');
    await openPaymentSlipPrint(
      orgId: _orgId ?? '', voucherId: '${v['id']}', lineKey: l.attKey, printedBy: ref.read(currentUserProvider)?.name ?? '',
      postedBy: '${v['posted_by_name'] ?? ''}', postedAt: pAt == null ? '' : DateFormat(orgTime('d MMM yyyy, HH:mm')).format(pAt.toLocal()),
      voucherNo: '${v['voucher_number'] ?? ''}', date: _voucherDate, paidFrom: _cashAccountName,
      paidTo: l.accountName, description: l.descCtrl.text.trim(), amount: double.tryParse(l.amtCtrl.text) ?? 0,
      lineNo: no, status: _status, orgName: ref.read(currentUserProvider)?.orgName ?? '',
      branchName: (ref.read(selectedBranchProvider)?['name'] as String?) ?? '', attachments: atts,
    );
  }

  Future<void> _importFromAdvice() async {
    final orgId = _orgId; if (orgId == null) return;
    final already = {for (final l in _lines) if (l.adviceLineId != null) l.adviceLineId!};
    final picked = await showAdviceImport(context, orgId: orgId, inThisVoucher: already);
    if (picked == null || picked.isEmpty || !mounted) return;
    setState(() {
      // a lone empty starter line makes way for the imported ones
      _lines.removeWhere((l) => l.accountId == null && l.amtCtrl.text.trim().isEmpty && l.descCtrl.text.trim().isEmpty && l.adviceLineId == null && _lines.length == 1);
      for (final a in picked) {
        final nl = _VLine();
        final acc = a.partyId.isEmpty ? null : _allAccounts.cast<Map<String, dynamic>?>().firstWhere((x) => '${x!['id']}' == a.partyId && (a.partyType.isEmpty || x['type'] == a.partyType), orElse: () => null);
        if (acc != null) { nl.accountId = acc['id'] as String; nl.accountName = acc['label'] as String; nl.accountType = acc['type'] as String; }
        nl.descCtrl.text = 'Advice ${a.adviceNo}${a.details.isNotEmpty ? ' · ${a.details}' : ''}${acc == null ? ' · ${a.partyName}' : ''}';
        nl.amtCtrl.text = a.amount.toStringAsFixed(2);
        nl.adviceId = a.adviceId; nl.adviceLineId = a.adviceLineId;
        _lines.add(nl);
      }
    });
    _refreshTotal();
    final missing = picked.where((a) => a.partyId.isEmpty || !_allAccounts.any((x) => '${x['id']}' == a.partyId)).length;
    _snack(missing > 0 ? '${picked.length} line(s) imported. $missing need an account chosen before saving.' : '${picked.length} line(s) imported from the advice');
  }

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
      List<Map<String, dynamic>> prom = [];
      try {
        final pr = await Supabase.instance.client.from('sales_promoters')
            .select('id, name, phone').eq('org_id', orgId).eq('is_active', true).order('name');
        prom = List<Map<String, dynamic>>.from(pr as List);
      } catch (_) {}
      // Postable accounts only. COA design: Group -> L1 -> L2 -> L3 -> L4 (the
      // named detail account). Rule: show Level-4 detail accounts; for a Level-3
      // branch that has no Level-4 beneath it, show the Level-3 itself as the
      // postable leaf. Hide L1/L2 and any Level-3 that DOES have children, so an
      // amount can never post to a parent (e.g. "5260 — Miscellaneous").
      final coaParentIds = <String>{
        for (final a in coa) if (a['parent_id'] != null) a['parent_id'].toString()
      };
      int lvlOf(Map a) => a['level'] is num ? (a['level'] as num).toInt() : int.tryParse('${a['level']}') ?? 0;
      bool isLeaf(Map a) => !coaParentIds.contains(a['id'].toString());
      final coaPostable = coa.where((a) {
        final lvl = lvlOf(a);
        if (lvl >= 4) return isLeaf(a);     // detail account only if childless
        if (lvl == 3) return isLeaf(a);     // Level-3 only when it has no children
        return false;                        // hide L1 / L2 and all parents
      }).toList();
      final all = <Map<String, dynamic>>[
        ...coaPostable.map((a) => {'id': a['id'], 'label': '${a['code'] != null ? '${a['code']} — ' : ''}${a['name']}', 'sub': _typeLabel(a['account_type']), 'type': 'coa'}),
        ...sup.map((s) => {'id': s['id'], 'label': '${s['code'] != null ? '${s['code']} — ' : ''}${s['name']}', 'sub': 'Supplier', 'type': 'supplier'}),
        ...cus.map((c) => {'id': c['id'], 'label': '${c['code'] != null ? '${c['code']} — ' : ''}${c['shop_name'] ?? ''}', 'sub': 'Customer', 'type': 'customer'}),
        ...prom.map((p) => {'id': p['id'], 'label': '${p['name']}${(p['phone'] as String?)?.isNotEmpty == true ? ' (${p['phone']})' : ''}', 'sub': 'Promoter', 'type': 'promoter'}),
      ];
      if (mounted) setState(() { _coaList = coa; _supplierList = sup; _customerList = cus; _allAccounts = all; _loadingMaster = false; });
    } catch (e) { if (mounted) { _snack(friendlyError('Could not load', e)); setState(() => _loadingMaster = false); } }
  }

  Future<void> _loadVouchers() async {
    final orgId = _orgId; if (orgId == null) return;
    setState(() => _loadingList = true);
    try {
      var q = Supabase.instance.client.from('cpv_vouchers').select().eq('org_id', orgId);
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
    return _allAccounts.where((a) =>
      matchesQuery('${a['label'] ?? ''} ${a['sub'] ?? ''}', q)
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
              openAppLink(context, '/erp/payment-vouchers?id=$vNum');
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
    for (final l in _lines) {
      l.dispose();
    }
    setState(() { _mobileList = false; _currentVoucher = null; _cashAccountId = null; _cashAccountName = ''; _status = 'draft'; _lines = [_VLine()]; _voucherDate = DateTime.now(); _voucherDateCtrl.text = DateFormat('dd MMM yyyy').format(_voucherDate); });
    _refreshTotal();
  }

  Future<void> _loadVoucher(Map<String, dynamic> v) async {
    try {
      final rows = await Supabase.instance.client.from('cpv_voucher_lines').select().eq('voucher_id', v['id'] as String).order('line_order');
      for (final l in _lines) {
        l.dispose();
      }
      List<dynamic> fileRows = [];
      try { fileRows = await Supabase.instance.client.from('cpv_line_files').select().eq('voucher_id', v['id'] as String).order('created_at'); } catch (_) {}
      final newLines = (rows as List).map((r) { final l = _VLine(); final k = r['att_key'] as String?; if (k != null && k.isNotEmpty) l.attKey = k; l.adviceId = r['advice_id'] as String?; l.adviceLineId = r['advice_line_id'] as String?;
        for (final fr in (fileRows as List).where((x) => x['att_key'] == l.attKey)) { l.files.saved.add(CpvSavedFile(fr['id'] as String, fr['path'] as String, fr['file_name'] as String? ?? 'file', fr['mime'] as String? ?? '')); } l.accountId = r['account_id'] as String?; l.accountName = r['account_name'] as String? ?? ''; l.accountType = r['account_type'] as String? ?? 'coa'; l.descCtrl.text = r['description'] as String? ?? ''; l.amtCtrl.text = (r['amount'] as num?)?.toStringAsFixed(2) ?? ''; return l; }).toList();
      if (mounted) { setState(() { _mobileList = false; _currentVoucher = v; _cashAccountId = v['cash_account_id'] as String?; _cashAccountName = v['cash_account_name'] as String? ?? ''; _status = v['status'] as String? ?? 'draft'; _lines = newLines.isEmpty ? [_VLine()] : newLines; _voucherDate = (() { final s = (v['voucher_date'] as String?) ?? ''; final iso = DateTime.tryParse(s); if (iso != null) return iso; try { return DateFormat('dd MMM yyyy').parse(s); } catch (_) {} return DateTime.now(); })(); _voucherDateCtrl.text = DateFormat('dd MMM yyyy').format(_voucherDate); }); _snap = _takeSnap(_lines.where((l) => l.accountId != null).toList()); _refreshTotal(); _loadAudit(v['id'] as String); }
    } catch (e) { _snack(friendlyError('Could not load', e)); }
  }

  Future<void> _save({bool post = false}) async {
    if (_saving) return; // guard: block double-submit
    if (_cashAccountId == null) { _snack('Select a cash account first'); return; }
    final validLines = _lines.where((l) => l.accountId != null).toList();
    if (validLines.isEmpty) { _snack('Add at least one line item'); return; }
    // No negative line amounts, and a positive total is required to post.
    if (validLines.any((l) => (double.tryParse(l.amtCtrl.text) ?? 0) < 0)) { _snack('Line amounts cannot be negative'); return; }
    if (post && validLines.fold<double>(0, (s, l) => s + (double.tryParse(l.amtCtrl.text) ?? 0)) <= 0) { _snack('Voucher total must be greater than zero to post'); return; }
    final orgId = _orgId; final bid = _branchId ?? ''; final userId = ref.read(currentUserProvider)?.id;
        final userName = ref.read(currentUserProvider)?.name ?? '';
    // Same receipt / transaction number already used in another CRV or CPV?
    final dupNote = orgId == null ? '' : await checkDuplicateRefs(context,
        orgId: orgId, narrations: [for (final l in validLines) l.descCtrl.text],
        amounts: [for (final l in validLines) double.tryParse(l.amtCtrl.text) ?? 0],
        voucherType: 'CPV', date: _voucherDate, branchId: bid,
        excludeVoucherId: _currentVoucher?['id'] as String?,
        excludeVoucherNumber: _currentVoucher?['voucher_number'] as String?);
    if (dupNote == null || !mounted) return;
    setState(() => _saving = true);
    SavingOverlay.show(context, label: post ? 'Posting…' : 'Saving…');
    try {
      final client = Supabase.instance.client;
      final total = validLines.fold<double>(0, (s, l) => s + (double.tryParse(l.amtCtrl.text) ?? 0));
      final dateStr = DateFormat('yyyy-MM-dd').format(_voucherDate);
      // Persist as DRAFT first — ALWAYS. The voucher is flipped to 'posted' only
      // after the GL posts cleanly (below). The old order (mark posted → post GL
      // → swallow GL error) left vouchers flagged posted with no cash entry when
      // a line hit a parent/group account; posting GL first and gating the flag
      // on its success means a bad line leaves a draft, never a posted ghost.
      String vid; String? vNum;
      final editNotes = <String>[];
      if (_currentVoucher != null) editNotes.addAll(_diffNotes(validLines));
      if (_currentVoucher == null) {
        // Number from the HIGHEST existing suffix, not the row count. Count+1
        // reuses numbers after any delete (delete #0009 → count drops → the
        // next voucher is numbered 0009 again), which is how five distinct
        // vouchers all ended up named CPV-2026-0009 in production.
        final existingNums = await client.from('cpv_vouchers').select('voucher_number').eq('org_id', orgId!);
        var maxSeq = 0;
        for (final r in (existingNums as List)) {
          final m = RegExp(r'(\d+)$').firstMatch((r['voucher_number'] as String?) ?? '');
          if (m != null) {
            final v = int.tryParse(m.group(1)!) ?? 0;
            if (v > maxSeq) maxSeq = v;
          }
        }
        vNum = '${await VoucherPrefix.of(orgId)}CPV-${DateTime.now().year}-${(maxSeq + 1).toString().padLeft(4, '0')}';
        vid = 'cpv_${DateTime.now().millisecondsSinceEpoch}';
        await client.from('cpv_vouchers').insert({'id': vid, 'org_id': orgId, 'branch_id': bid, 'voucher_number': vNum, 'voucher_date': dateStr, 'cash_account_id': _cashAccountId, 'cash_account_name': _cashAccountName, 'status': 'draft', 'total_amount': total, 'created_by': userId});
        for (var i = 0; i < validLines.length; i++) { final l = validLines[i]; await client.from('cpv_voucher_lines').insert({'id': uniqueId('cpvl'), 'voucher_id': vid, 'account_type': l.accountType, 'account_id': l.accountId, 'account_name': l.accountName, 'description': l.descCtrl.text.trim(), 'amount': double.tryParse(l.amtCtrl.text) ?? 0, 'line_order': i, 'att_key': l.attKey, if (l.adviceLineId != null) 'advice_id': l.adviceId, if (l.adviceLineId != null) 'advice_line_id': l.adviceLineId}); }
        final created = await client.from('cpv_vouchers').select().eq('id', vid).single();
        setState(() { _currentVoucher = created; _status = 'draft'; }); _logAudit('created', notes: _summary(validLines));
      } else {
        vid = _currentVoucher!['id'] as String;
        vNum = _currentVoucher!['voucher_number'] as String?;
        await client.from('cpv_vouchers').update({'voucher_date': dateStr, 'cash_account_id': _cashAccountId, 'cash_account_name': _cashAccountName, 'status': 'draft', 'total_amount': total}).eq('id', vid);
        await client.from('cpv_voucher_lines').delete().eq('voucher_id', vid);
        for (var i = 0; i < validLines.length; i++) { final l = validLines[i]; await client.from('cpv_voucher_lines').insert({'id': uniqueId('cpvl'), 'voucher_id': vid, 'account_type': l.accountType, 'account_id': l.accountId, 'account_name': l.accountName, 'description': l.descCtrl.text.trim(), 'amount': double.tryParse(l.amtCtrl.text) ?? 0, 'line_order': i, 'att_key': l.attKey, if (l.adviceLineId != null) 'advice_id': l.adviceId, if (l.adviceLineId != null) 'advice_line_id': l.adviceLineId}); }
        setState(() { _status = 'draft'; _currentVoucher = {..._currentVoucher!, 'status': 'draft'}; });
      }
      var fileFails = 0;
      if (orgId != null) { fileFails = await _syncFiles(vid, orgId, validLines, userId); if (mounted) setState(() {}); }
      if (editNotes.isNotEmpty) _logAudit('edited', notes: editNotes.join('\n'));
      _snap = _takeSnap(validLines);
      if (fileFails > 0) _snack('Voucher saved, but $fileFails file(s) did not upload. Open the line and save again to retry.');
      if (dupNote.isNotEmpty) {
        _logAudit('duplicate_reference', notes: dupNote);
        if (_currentVoucher != null) {
          linkDuplicateRefEvent(_currentVoucher!['id'] as String, _currentVoucher!['voucher_number'] as String?);
        }
      }
      if (post && orgId != null) {
        // Mark posted, then post the GL through the ATOMIC, balance-guarded
        // server function post_cpv. It runs in one transaction: deletes any
        // prior GL for this voucher, writes the entry + every line, and RAISES
        // if debits != credits. A partial/unbalanced entry is therefore
        // impossible. If it raises, we revert the voucher to draft so we never
        // leave a posted-but-no-GL (or posted-but-unbalanced) voucher — the
        // exact failure the old client-side line-by-line poster could produce.
        await client.from('cpv_vouchers').update({'status': 'posted', 'posted_by': userId, 'posted_at': DateTime.now().toUtc().toIso8601String(), 'posted_by_name': userName}).eq('id', vid);
        try {
          await client.rpc('post_cpv', params: {'p_voucher_id': vid});
        } catch (glErr) {
          await client.from('cpv_vouchers').update({'status': 'draft', 'posted_by': null, 'posted_at': null, 'posted_by_name': null}).eq('id', vid);
          setState(() { _status = 'draft'; _currentVoucher = {..._currentVoucher!, 'status': 'draft'}; });
          rethrow;
        }
        setState(() { _status = 'posted'; _currentVoucher = {..._currentVoucher!, 'status': 'posted'}; });
        _logAudit('posted', notes: _summary(validLines));
        { if (fileFails == 0) _snack('Voucher ${vNum ?? ''} posted ✓'); }
      } else {
        { if (fileFails == 0) _snack('Voucher ${vNum ?? ''} saved'); }
      }
      await _loadVouchers();
    } catch (e) { _snack('$e'.contains('advice_line_uq') ? 'One of the imported advice lines is already on another voucher. Remove that line and save again.' : friendlyError('That did not save', e)); }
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
        // Reverse the GL first: remove this voucher's journal entry + lines so
        // deleting the voucher also unwinds its Cash/AP posting. Without this,
        // the GL keeps crediting Cash in Hand for a voucher that no longer
        // exists (orphaned entry).
        if (orgId != null) {
          final prior = await client.from('journal_entries').select('id')
              .eq('org_id', orgId).eq('reference_type', 'cpv').eq('reference_id', vid);
          for (final e in (prior as List)) {
            await client.from('journal_lines').delete().eq('entry_id', e['id'] as String);
          }
          await client.from('journal_entries').delete()
              .eq('org_id', orgId).eq('reference_type', 'cpv').eq('reference_id', vid);
          // legacy id scheme fallback
          await client.from('journal_lines').delete().eq('entry_id', 'je_cpv_' + vid);
          await client.from('journal_entries').delete().eq('id', 'je_cpv_' + vid);
        }
        try {
          final fs = await client.from('cpv_line_files').select('path').eq('voucher_id', vid);
          if ((fs as List).isNotEmpty) await client.storage.from(kCpvBucket).remove([for (final r in fs) r['path'] as String]);
          await client.from('cpv_line_files').delete().eq('voucher_id', vid);
        } catch (_) {}
        await client.from('cpv_voucher_lines').delete().eq('voucher_id', vid);
        await client.from('cpv_vouchers').delete().eq('id', vid);
        _snack('Deleted & GL reversed');
        _newVoucher();
        await _loadVouchers();
      }
    } catch (e) { _snack(friendlyError('That did not save', e)); }
  }

  Future<void> _loadAudit(String voucherId) async {
    try {
      final rows = await Supabase.instance.client.from('cpv_audit_trail').select().eq('voucher_id', voucherId).order('performed_at');
      if (mounted) setState(() => _auditTrail = List<Map<String, dynamic>>.from(rows));
    } catch (_) {}
  }

  Future<void> _logAudit(String action, {String? notes}) async {
    if (_currentVoucher == null) return;
    final userId = ref.read(currentUserProvider)?.id;
    final userName = ref.read(currentUserProvider)?.name ?? '';
    try {
      await Supabase.instance.client.from('cpv_audit_trail').insert({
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

  // ── Audit helpers ──────────────────────────────────────────────────────────
  Map<String, dynamic>? _snap; // what the voucher looked like when loaded / last saved

  Map<String, dynamic> _takeSnap(List<_VLine> ls) => {
    'date': DateFormat('dd MMM yyyy').format(_voucherDate),
    'cash': _cashAccountName,
    'lines': [for (final l in ls) {'key': l.attKey, 'acc': l.accountName, 'desc': l.descCtrl.text.trim(), 'amt': double.tryParse(l.amtCtrl.text) ?? 0.0}],
  };

  String _summary(List<_VLine> ls) {
    final tot = ls.fold<double>(0, (t, l) => t + (double.tryParse(l.amtCtrl.text) ?? 0));
    final out = <String>['Paid from ${_cashAccountName.isEmpty ? '-' : _cashAccountName}  •  Total Rs. ${money(tot)}  •  ${ls.length} line${ls.length == 1 ? '' : 's'}'];
    for (var i = 0; i < ls.length && i < 8; i++) {
      final d = ls[i].descCtrl.text.trim();
      out.add('${i + 1}. ${ls[i].accountName} — Rs. ${money(double.tryParse(ls[i].amtCtrl.text) ?? 0)}${d.isEmpty ? '' : ' ($d)'}');
    }
    if (ls.length > 8) out.add('…and ${ls.length - 8} more');
    return out.join('\n');
  }

  /// Plain-words list of what the person changed since the last load / save.
  List<String> _diffNotes(List<_VLine> ls) {
    final old = _snap; if (old == null) return [];
    final out = <String>[];
    final now = _takeSnap(ls);
    if (old['date'] != now['date']) out.add('Date: ${old['date']} → ${now['date']}');
    if (old['cash'] != now['cash']) out.add('Paid from: ${old['cash']} → ${now['cash']}');
    final oldLines = {for (final l in (old['lines'] as List)) l['key'] as String: l as Map};
    final newKeys = <String>{};
    final nl = now['lines'] as List;
    for (var i = 0; i < nl.length; i++) {
      final n = nl[i] as Map; final k = n['key'] as String; newKeys.add(k);
      final o = oldLines[k];
      if (o == null) { out.add('Line ${i + 1} added: ${n['acc']} — Rs. ${money(n['amt'] as double)}'); continue; }
      final ch = <String>[];
      if (o['acc'] != n['acc']) ch.add('account ${o['acc']} → ${n['acc']}');
      if ((o['amt'] as double) != (n['amt'] as double)) ch.add('amount Rs. ${money(o['amt'] as double)} → Rs. ${money(n['amt'] as double)}');
      if (o['desc'] != n['desc']) ch.add('description "${o['desc']}" → "${n['desc']}"');
      if (ch.isNotEmpty) out.add('Line ${i + 1} (${n['acc']}): ${ch.join('; ')}');
    }
    for (final e in oldLines.entries) { if (!newKeys.contains(e.key)) out.add('Line removed: ${e.value['acc']} — Rs. ${money(e.value['amt'] as double)}'); }
    for (var i = 0; i < ls.length; i++) {
      for (final f in ls[i].files.pending) { out.add('Line ${i + 1}: attached ${f.name}'); }
      for (final f in ls[i].files.removed) { out.add('Line ${i + 1}: removed file ${f.name}'); }
    }
    return out;
  }

  static const _auditLabels = {
    'created': 'Created', 'posted': 'Posted', 'unlocked': 'Unlocked for editing', 'edited': 'Edited',
    'duplicate_reference': 'Duplicate reference warning',
  };

  void _showAuditTrail() {
    showDialog(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Audit Trail'),
      content: SizedBox(width: isNarrowWidth(context) ? double.maxFinite : 520, child: _auditTrail.isEmpty
          ? const Padding(padding: EdgeInsets.symmetric(vertical: 8), child: Text('No audit records yet.', style: TextStyle(color: AppTheme.textSecondary)))
          : ListView.separated(
              shrinkWrap: true,
              itemCount: _auditTrail.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (_, i) {
                final e = _auditTrail[_auditTrail.length - 1 - i]; // newest first
                final raw = e['performed_at'] as String? ?? '';
                final dt = DateTime.tryParse(raw); final at = dt == null ? raw : DateFormat(orgTime('d MMM yyyy, HH:mm')).format(dt.toLocal());
                final who = e['performed_by_name'] as String? ?? 'Unknown';
                return ListTile(
                  dense: true,
                  leading: Icon(_auditIcon(e['action'] as String? ?? ''), size: 18, color: _auditColor(e['action'] as String? ?? '')),
                  title: Text(_auditLabels[e['action']] ?? (e['action'] as String? ?? '').replaceAll('_', ' '), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
                  subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('$who  •  $at', style: const TextStyle(fontSize: 11)),
                    if (((e['notes'] as String?) ?? '').trim().isNotEmpty) Padding(padding: const EdgeInsets.only(top: 4), child: Text((e['notes'] as String).trim(), style: const TextStyle(fontSize: 11.5, color: Color(0xFF2D3748), height: 1.35))),
                  ]),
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
    final reasonCtrl = TextEditingController();
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Unlock Voucher?'),
      content: SizedBox(width: isNarrowWidth(context) ? double.maxFinite : 380, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('This sets the voucher back to Draft so it can be edited. It must be posted again afterwards.'),
        const SizedBox(height: 12),
        TextField(controller: reasonCtrl, autofocus: true, maxLines: 2, decoration: const InputDecoration(labelText: 'Why are you unlocking it?', hintText: 'e.g. wrong amount on line 2', border: OutlineInputBorder())),
      ])),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Unlock'), style: ElevatedButton.styleFrom(backgroundColor: Colors.orange)),
      ],
    ));
    final reason = reasonCtrl.text.trim();
    reasonCtrl.dispose();
    if (ok != true || !mounted) return;
    try {
      await Supabase.instance.client.from('cpv_vouchers').update({'status': 'draft'}).eq('id', _currentVoucher!['id'] as String);
      setState(() { _status = 'draft'; _currentVoucher = {..._currentVoucher!, 'status': 'draft'}; }); _logAudit('unlocked', notes: reason.isEmpty ? 'Reopened for editing (no reason given)' : 'Reason: $reason');
      _snack('Voucher unlocked for editing');
    } catch (e) { _snack(friendlyError('That did not save', e)); }
  }

  // JV-style print (shared with the other cash voucher): org + title, meta,
  // striped grid, total, amount in words, signature footprints.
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
      title: 'Cash Payment Voucher',
      voucherNo: '${v['voucher_number'] ?? ''}',
      date: _voucherDate,
      cashLabel: 'Paid from',
      cashAccount: _cashAccountName,
      status: _status,
      partyHeader: 'Paid to (Account / Party)',
      orgName: ref.read(currentUserProvider)?.orgName ?? '',
      branchName: (ref.read(selectedBranchProvider)?['name'] as String?) ?? '',
      lines: [for (final l in lines) CashVoucherLine(l.accountName, l.descCtrl.text.trim(), double.tryParse(l.amtCtrl.text) ?? 0, attachCount: l.files.count)],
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
      ],
    );
  }

  Widget _drawerWrap(bool narrow, Widget w) => narrow ? Expanded(child: w) : w;

  @override
  Widget build(BuildContext context) {
    // Branch toggle: reload the voucher list scoped to the newly selected
    // branch, and start a fresh voucher so a stale one from the previous
    // branch is never edited/posted under the new branch.
    ref.listen(selectedBranchProvider, (prev, next) {
      if (prev?['id'] != next?['id']) {
        _newVoucher();
        _loadVouchers();
      }
    });
    final filtered = _listSearch.isEmpty ? _vouchers : _vouchers.where((v) { return matchesQuery('${v['voucher_number'] ?? ''} ${v['cash_account_name'] ?? ''}', _listSearch); }).toList();
    final cashFiltered = _cashAccSearch.isEmpty ? _cashAccounts : _cashAccounts.where((a) => matchesQuery('${a['label'] ?? ''}', _cashAccSearch)).toList();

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
          if (_currentVoucher != null && !narrow) IconButton(icon: const Icon(Icons.history_outlined, size: 20), onPressed: _showAuditTrail, tooltip: 'Audit Trail'),
          if (_currentVoucher != null && !narrow) IconButton(icon: const Icon(Icons.print_outlined, size: 20), onPressed: _print, tooltip: 'Print'),
          if (_currentVoucher != null && !narrow) IconButton(icon: const Icon(Icons.delete_outline, size: 20, color: Colors.red), onPressed: _delete, tooltip: 'Delete'),
          if (narrow) PopupMenuButton<String>(
            padding: EdgeInsets.zero, icon: const Icon(Icons.more_vert, size: 20),
            onSelected: (a) { if (a == 'audit') { _showAuditTrail(); } else if (a == 'print') { _print(); } else if (a == 'delete') { _delete(); } else if (a == 'x') {} },
            itemBuilder: (_) => [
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
        if (!narrow) Container(color: const Color(0xFFF8F9FA), padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7), child: Row(children: [
          const SizedBox(width: 28),
          Expanded(flex: 4, child: Text('Account / Party', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.textSecondary))),
          SizedBox(width: 8),
          Expanded(flex: 3, child: Text('Description', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.textSecondary))),
          SizedBox(width: 8),
          SizedBox(width: _paperless ? 64 : 0),
          SizedBox(width: 130, child: Text('Amount (Rs.)', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.textSecondary), textAlign: TextAlign.right)),
          SizedBox(width: 30),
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
                paperless: _paperless, hasVoucher: _currentVoucher != null,
                onFiles: () async { if (!_isLocked && _lines[i].files.count == 0) { await pickCpvFilesDirect(context, _lines[i].files); if (mounted) setState(() {}); return; } await showCpvLineFiles(context, files: _lines[i].files, title: 'Line ${i + 1} · files', locked: _isLocked); if (mounted) setState(() {}); },
                onPrintLine: () => _printLine(_lines[i], i + 1),
                autoFocus: _lines[i].id == _pendingFocusId,
                onRemove: () => _removeLine(i),
                onNextLine: i == _lines.length - 1 ? _addLine : () {},
                onChanged: () { setState(() {}); _refreshTotal(); }, // account pick — infrequent
                onAmountChanged: _refreshTotal,                      // per keystroke — total only
              ),
            )),
        // Footer
        Container(decoration: const BoxDecoration(color: Colors.white, border: Border(top: BorderSide(color: AppTheme.border))), padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10), child: rowOrWrap(narrow, [
          if (!_isLocked) TextButton.icon(icon: const Icon(Icons.add, size: 15), label: const Text('Add Line'), onPressed: _addLine),
          if (!_isLocked && _paperless) OutlinedButton.icon(icon: const Icon(Icons.request_quote_outlined, size: 15), label: const Text('Import from advice'), onPressed: _importFromAdvice),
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

  List<Map<String, dynamic>> get _filtered => _q.isEmpty ? widget.items : widget.items.where((a) => matchesQuery('${a['label'] ?? ''}', _q)).toList();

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
  String attKey = uniqueId('att'); // stable across saves; files hang off this
  final CpvLineFiles files = CpvLineFiles();
  String? adviceId, adviceLineId; // set when imported from a payment advice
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
  final bool paperless, hasVoucher;
  final VoidCallback onFiles, onPrintLine;
  final VoidCallback onRemove, onNextLine, onChanged, onAmountChanged;
  const _LineWidget({super.key, required this.line, required this.lineNum, required this.allAccounts, required this.filterFn, required this.locked, required this.paperless, required this.hasVoucher, required this.onFiles, required this.onPrintLine, required this.onRemove, required this.onNextLine, required this.onChanged, required this.onAmountChanged, this.autoFocus = false});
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
    const itemH = 32.0; // approximate option row height
    final target = (_hl * itemH - 64).clamp(0.0, _dropScroll.position.maxScrollExtent).toDouble();
    _dropScroll.jumpTo(target);
  }

  // Arrow keys move the highlight, Enter selects (handled by onSubmitted),
  // Escape closes. Handled at the Focus level so the TextField never sees the
  // arrow keys (which would otherwise just move the caret).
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
            // Enter selects the keyboard-highlighted option (arrows to move),
            // then focus jumps to Description -> Amount -> next line.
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
      if (widget.paperless) SizedBox(width: 64, child: Row(mainAxisSize: MainAxisSize.min, children: [
        Tooltip(message: widget.line.files.count == 0 ? (widget.locked ? 'No files' : 'Attach files or photos') : '${widget.line.files.count} file(s)', child: InkWell(onTap: (widget.locked && widget.line.files.count == 0) ? null : widget.onFiles, borderRadius: BorderRadius.circular(4), child: Padding(padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 4), child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.attach_file, size: 16, color: widget.line.files.count > 0 ? AppTheme.primary : Colors.grey.shade500),
          if (widget.line.files.count > 0) Text('${widget.line.files.count}', style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.primary)),
        ])))),
        if (widget.hasVoucher && widget.line.accountId != null) Tooltip(message: 'Print this line with its files', child: InkWell(onTap: widget.onPrintLine, borderRadius: BorderRadius.circular(4), child: Padding(padding: const EdgeInsets.all(4), child: Icon(Icons.print_outlined, size: 15, color: Colors.grey.shade600)))),
      ])),
      SizedBox(width: widget.paperless ? 6 : 0),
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
      SizedBox(width: 26, child: widget.locked ? const SizedBox() : IconButton(icon: const Icon(Icons.close, size: 13), onPressed: widget.onRemove, color: Colors.red.shade300, padding: EdgeInsets.zero, visualDensity: VisualDensity.compact)),
    ]));
  }
}
