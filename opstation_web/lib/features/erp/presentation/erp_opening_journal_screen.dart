// ignore_for_file: avoid_web_libraries_in_flutter
import '../../../core/utils/app_link.dart';
import 'dart:html' as html;
import 'package:opstation_web/core/utils/friendly_error.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/format/money.dart';
import '../../../core/search/text_search.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/layout/main_layout.dart';
import '../../auth/auth_controller.dart';
import '../../../core/permissions/access_control.dart';
import 'package:opstation_web/core/widgets/branch_empty_hint.dart';
import 'package:opstation_web/core/widgets/voucher_sort.dart';
import '../services/voucher_prefix.dart';

class _JvLine {
  static int _seq = 0;
  final String id = 'jvl_${DateTime.now().microsecondsSinceEpoch}_${_seq++}';
  String? accountId; String accountName = ''; String accountType = 'coa';
  String? glAccountId; // GL account a party line was loaded with (keeps 1420 advances on 1420)
  final TextEditingController descCtrl   = TextEditingController();
  final TextEditingController debitCtrl  = TextEditingController();
  final TextEditingController creditCtrl = TextEditingController();
  double get debit  => double.tryParse(debitCtrl.text)  ?? 0;
  double get credit => double.tryParse(creditCtrl.text) ?? 0;
  void dispose() { descCtrl.dispose(); debitCtrl.dispose(); creditCtrl.dispose(); }
}

class ErpOpeningJournalScreen extends ConsumerStatefulWidget {
  const ErpOpeningJournalScreen({super.key});
  @override ConsumerState<ErpOpeningJournalScreen> createState() => _State();
}

class _State extends ConsumerState<ErpOpeningJournalScreen> {
  List<Map<String,dynamic>> _vouchers = []; bool _drawerOpen = true, _loadingList = true;
  final Map<String, String> _branchNames = {};
  String _listSearch = ''; OverlayEntry? _ctxOverlay;
  Map<String,dynamic>? _current; DateTime _date = DateTime.now();
  final _dateCtrl = TextEditingController(); final _narCtrl = TextEditingController();
  String _status = 'draft'; List<_JvLine> _lines = [];
  // Long vouchers (e.g. customer openings, 1,500+ lines) are shown 50 lines at a time, with a search.
  static const int _linePageSize = 50; static const int _pagedAbove = 60;
  int _linePage = 0; String _lineQuery = ''; final _lineQueryCtrl = TextEditingController();
  List<Map<String,dynamic>> _coaList = [];
  List<Map<String,dynamic>> _supplierList = [];
  List<Map<String,dynamic>> _customerList = [];
  List<Map<String,dynamic>> _allAccounts = [];
  List<Map<String,dynamic>> _auditTrail = [];
  List<Map<String,dynamic>> _lineHistory = []; // old lines, one row per replaced line
  List<Map<String,dynamic>> _curLines = [];     // the lines as saved now
  bool _loadingMaster = true, _saving = false;
  String? _pendingFocusId;
  int _auditSeq = 0;

  String? get _orgId    => ref.read(currentUserProvider)?.orgId;
  String? get _branchId => ref.read(selectedBranchProvider)?['id'] as String?;
  bool get _isLocked => _status == 'posted';
  double get _totalDr => _lines.fold(0, (s,l) => s + l.debit);
  double get _totalCr => _lines.fold(0, (s,l) => s + l.credit);
  bool get _balanced  => (_totalDr - _totalCr).abs() < 0.005 && _totalDr > 0;
  bool get _canPost   => _balanced && _lines.where((l) => l.accountId != null).length >= 2;

  @override void initState() {
    super.initState();
    _dateCtrl.text = DateFormat('dd MMM yyyy').format(_date);
    _lines = [_JvLine(), _JvLine()];
    WidgetsBinding.instance.addPostFrameCallback((_) { _loadMaster(); _loadVouchersAndAutoSelect(); _ensureAccessReady(); });
  }
  @override void dispose() { _lineQueryCtrl.dispose(); _ctxOverlay?.remove(); _dateCtrl.dispose(); _narCtrl.dispose(); for (final l in _lines) {
    l.dispose();
  } super.dispose(); }
  void _snack(String m) { if (!mounted) return; ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating)); }

  // Cold-refresh access fix: currentUserProvider can populate without notifying
  // accessProvider's watch, so accessProvider stays parked on its first (null-user)
  // run and access never resolves. Invalidating it forces a re-read of the
  // now-populated user. Capped poll; stops as soon as access is resolved.
  void _ensureAccessReady([int tries = 0]) {
    if (!mounted) return;
    final a = ref.read(accessSyncProvider);
    if (a != null && a.role != null) return;
    if (tries >= 25) return;
    ref.invalidate(accessProvider);
    Future.delayed(const Duration(milliseconds: 300), () => _ensureAccessReady(tries + 1));
  }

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

  Future<void> _loadMaster() async {
    final orgId = _orgId;
    if (orgId == null) { await Future.delayed(const Duration(milliseconds: 500)); if (mounted) _loadMaster(); return; }
    try {
      final res  = await Supabase.instance.client.rpc('get_voucher_master', params: {'p_org_id': orgId});
      final data = res as Map<String,dynamic>;
      final coa  = List<Map<String,dynamic>>.from((data['coa']       as List?) ?? []);
      final sup  = List<Map<String,dynamic>>.from((data['suppliers'] as List?) ?? []);
      final cus  = List<Map<String,dynamic>>.from((data['customers'] as List?) ?? []);
      final all = <Map<String,dynamic>>[
        // Postable leaves only: Level-4 detail accounts, or a Level-3 with no
        // Level-4 beneath it. Never a parent/group (matches the DB post guard and
        // the CPV/CRV pickers).
        ...coa.where((a) => !coa.any((b) => b['parent_id'] == a['id']) && ((a['level'] is num ? (a['level'] as num).toInt() : int.tryParse('${a['level']}') ?? 0) >= 3)).map((a) => {
          'id': a['id'],
          'label': "${a['code'] != null ? '${a['code']} — ' : ''}${a['name']}",
          'sub': _typeLabel(a['account_type']),
          'account_type': a['account_type'],
          'type': 'coa',
        }),
        ...sup.map((s) => {
          'id': s['id'],
          'label': "${s['code'] != null ? '${s['code']} — ' : ''}${s['name']}",
          'sub': 'Supplier', 'type': 'supplier',
        }),
        ...cus.map((c) => {
          'id': c['id'],
          'label': "${c['code'] != null ? '${c['code']} — ' : ''}${c['shop_name'] ?? ''}",
          'sub': 'Customer', 'type': 'customer',
        }),
      ];
      if (mounted) setState(() { _coaList = coa; _supplierList = sup; _customerList = cus; _allAccounts = all; _loadingMaster = false; });
    } catch (e) { if (mounted) { _snack(friendlyError('Could not load', e)); setState(() => _loadingMaster = false); } }
  }

  List<Map<String,dynamic>> _filterAccounts(String q) {
    if (q.isEmpty) return _allAccounts.take(50).toList();
    return _allAccounts.where((a) =>
      matchesQuery('${a['label'] ?? ''} ${a['sub'] ?? ''}', q)
    ).take(200).toList();
  }

  Future<void> _loadVouchers() async {
    final orgId = _orgId; if (orgId == null) return;
    setState(() => _loadingList = true);
    try {
      // ALL branches, deliberately. Opening journals are a handful of one-time
      // entries; scoping the list to the selected branch made JVs entered under
      // another branch (e.g. Central Warehouse) look like they didn't exist.
      // Each row shows its branch tag instead.
      final rows = await Supabase.instance.client.from('journal_entries').select()
          .eq('org_id', orgId).eq('reference_type', 'opening_jv')
          .order('created_at', ascending: false).limit(200);
      if (_branchNames.isEmpty) {
        try {
          final brs = await Supabase.instance.client.from('branches').select('id, name').eq('org_id', orgId);
          for (final b in (brs as List)) { _branchNames[b['id'] as String] = b['name'] as String? ?? ''; }
        } catch (_) {}
      }
      if (mounted) setState(() { _vouchers = List<Map<String,dynamic>>.from(rows); _loadingList = false; });
    } catch (e) { if (mounted) setState(() => _loadingList = false); }
  }

  Future<void> _loadVouchersAndAutoSelect() async {
    await _loadVouchers(); if (!mounted) return;
    final href = html.window.location.href; final qIdx = href.indexOf('?'); if (qIdx == -1) return;
    final params = Uri.splitQueryString(href.substring(qIdx + 1)); final targetId = params['id'];
    if (targetId != null) { final m = _vouchers.where((v) => v['entry_number'] == targetId).toList(); if (m.isNotEmpty) _loadVoucher(m.first); }
  }

  void _showCtxMenu(Offset pos, Map<String,dynamic> v) {
    _ctxOverlay?.remove();
    _ctxOverlay = OverlayEntry(builder: (_) => Stack(children: [
      Positioned.fill(child: GestureDetector(behavior: HitTestBehavior.opaque,
        onTap: () { _ctxOverlay?.remove(); _ctxOverlay = null; },
        onSecondaryTap: () { _ctxOverlay?.remove(); _ctxOverlay = null; })),
      Positioned(left: pos.dx, top: pos.dy, child: Material(elevation: 8, borderRadius: BorderRadius.circular(8),
        child: IntrinsicWidth(child: Column(mainAxisSize: MainAxisSize.min, children: [
          InkWell(onTap: () {
            final num = v['entry_number'] as String? ?? '';
            final href = html.window.location.href; final hIdx = href.indexOf('#');
            final origin = hIdx != -1 ? href.substring(0, hIdx) : href;
            openAppLink(context, '/financials/opening-journal?id=' + num);
            _ctxOverlay?.remove(); _ctxOverlay = null;
          }, child: const Padding(padding: EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.open_in_new, size: 15, color: AppTheme.textSecondary), SizedBox(width: 10),
              Text('Open in new tab', style: TextStyle(fontSize: 13))]))),
        ])))),
    ]));
    Overlay.of(context).insert(_ctxOverlay!);
  }

  void _addLine() {
    final nl = _JvLine();
    setState(() { if (_lines.length > _pagedAbove) { _lineQuery = ''; _lineQueryCtrl.clear(); _linePage = 1 << 20; } _lines.add(nl); _pendingFocusId = nl.id; });
    WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) setState(() => _pendingFocusId = null); });
  }

  // Lines shown on screen. Short vouchers show every line; long ones are paged + searchable
  // so the page stays fast (each line is a heavy widget).
  List<Widget> _lineRows(bool editable) {
    final q = _lineQuery.trim().toLowerCase();
    final idx = <int>[];
    for (var i = 0; i < _lines.length; i++) {
      if (q.isEmpty || _lines[i].accountName.toLowerCase().contains(q) || _lines[i].descCtrl.text.toLowerCase().contains(q)) idx.add(i);
    }
    final paged = _lines.length > _pagedAbove;
    final pages = paged ? ((idx.length + _linePageSize - 1) ~/ _linePageSize).clamp(1, 1 << 30).toInt() : 1;
    final page = _linePage.clamp(0, pages - 1).toInt();
    final slice = paged ? idx.skip(page * _linePageSize).take(_linePageSize).toList() : idx;
    final from = idx.isEmpty ? 0 : page * _linePageSize + 1;
    final to = paged ? (page * _linePageSize + slice.length) : idx.length;
    return [
      if (paged) Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border))),
        child: Row(children: [
          SizedBox(width: 300, child: TextField(controller: _lineQueryCtrl, style: const TextStyle(fontSize: 12),
            onChanged: (v) => setState(() { _lineQuery = v; _linePage = 0; }),
            decoration: InputDecoration(hintText: 'Search this voucher\'s lines (name or note)...', isDense: true,
              prefixIcon: const Icon(Icons.search, size: 16),
              suffixIcon: _lineQuery.isEmpty ? null : IconButton(icon: const Icon(Icons.close, size: 14), onPressed: () => setState(() { _lineQuery = ''; _lineQueryCtrl.clear(); _linePage = 0; })),
              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(6), borderSide: const BorderSide(color: Color(0xFFBDBDBD)))))),
          const Spacer(),
          Text(idx.isEmpty ? 'No matching lines' : 'Lines $from-$to of ${idx.length}${q.isEmpty ? '' : ' (filtered from ${_lines.length})'}',
            style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
          IconButton(icon: const Icon(Icons.chevron_left), tooltip: 'Previous', onPressed: page > 0 ? () => setState(() => _linePage = page - 1) : null),
          IconButton(icon: const Icon(Icons.chevron_right), tooltip: 'Next', onPressed: page < pages - 1 ? () => setState(() => _linePage = page + 1) : null),
        ])),
      for (final i in slice) _JvLineWidget(
        key: ValueKey('jvline_${_lines[i].id}'),
        line: _lines[i], lineNum: i + 1,
        filterFn: _filterAccounts, locked: !editable,
        autoFocus: _lines[i].id == _pendingFocusId,
        onRemove: () => _removeLine(i),
        onNextLine: i == _lines.length - 1 ? _addLine : () {},
        onChanged: () => setState(() {}),
      ),
    ];
  }

  void _removeLine(int i) { setState(() { _lines[i].dispose(); _lines.removeAt(i); }); if (_lines.length < 2) _addLine(); }
  void _newVoucher() {
    for (final l in _lines) {
      l.dispose();
    }
    setState(() { _linePage = 0; _lineQuery = ''; _lineQueryCtrl.clear(); _current = null; _status = 'draft'; _lines = [_JvLine(), _JvLine()];
      _auditTrail = []; _lineHistory = []; _curLines = []; _date = DateTime.now(); _dateCtrl.text = DateFormat('dd MMM yyyy').format(_date); _narCtrl.clear(); });
  }

  Future<void> _loadVoucher(Map<String,dynamic> v) async {
    try {
      final rows = await Supabase.instance.client.from('journal_lines').select().eq('entry_id', v['id'] as String).order('line_order');
      for (final l in _lines) {
        l.dispose();
      }
      final newLines = (rows as List).map((r) {
        final l = _JvLine();
        l.accountType = r['account_type'] as String? ?? 'coa';
        final pid = r['party_id'] as String?;
        final savedAccId = r['account_id'] as String?;
        // Lines written by SQL/imports often carry the party on party_id but a
        // generic account_type ('coa' / null). Infer the party type so the
        // vendor/customer link survives a re-save instead of collapsing into a
        // bare AP/AR line.
        if (pid != null && l.accountType != 'supplier' && l.accountType != 'customer') {
          final acc = savedAccId ?? '';
          if (pid.startsWith('sup_') || acc.endsWith('_2110') || _supplierList.any((s) => s['id'] == pid)) {
            l.accountType = 'supplier';
          } else if (pid.startsWith('cust_') || acc.endsWith('_1210') || _customerList.any((c) => c['id'] == pid)) {
            l.accountType = 'customer';
          }
        }
        if ((l.accountType == 'supplier' || l.accountType == 'customer') && pid != null) {
          l.accountId = pid;            // restore the picker selection to the actual party
          l.glAccountId = savedAccId;
        } else {
          l.accountId = savedAccId;
        }
        final savedName = r['account_name'] as String?;
        if (savedName != null && savedName.isNotEmpty) {
          l.accountName = savedName;
        } else {
          final m = _allAccounts.firstWhere((a) => a['id'] == l.accountId, orElse: () => {});
          l.accountName = m.isNotEmpty ? (m['label'] as String? ?? '') : (l.accountId ?? '');
        }
        l.descCtrl.text = r['description'] as String? ?? '';
        final dr = (r['debit']  as num? ?? 0).toDouble(); final cr = (r['credit'] as num? ?? 0).toDouble();
        if (dr > 0) l.debitCtrl.text  = dr.toStringAsFixed(2);
        if (cr > 0) l.creditCtrl.text = cr.toStringAsFixed(2);
        return l;
      }).toList();
      final d = DateTime.tryParse(v['entry_date'] as String? ?? '') ?? DateTime.now();
      if (mounted) {
        setState(() { _linePage = 0; _lineQuery = ''; _lineQueryCtrl.clear(); _current = v; _status = v['status'] as String? ?? 'draft';
        _lines = newLines.isEmpty ? [_JvLine(), _JvLine()] : newLines;
        _date = d; _dateCtrl.text = DateFormat('dd MMM yyyy').format(d);
        _narCtrl.text = v['description'] as String? ?? ''; });
      }
      _loadAudit(v['id'] as String);
    } catch (e) { _snack(friendlyError('Could not load', e)); }
  }

  Future<void> _save({bool post = false}) async {
    final valid = _lines.where((l) => l.accountId != null && (l.debit + l.credit) > 0).toList();
    if (valid.isEmpty) { _snack('Add at least one account line'); return; }
    // A line with an amount but no account is counted in the on-screen Dr/Cr
    // totals (_balanced) yet is NOT inserted below — posting it would write an
    // unbalanced entry. Block it so the posted lines always balance.
    final dangling = _lines.where((l) => l.accountId == null && (l.debit + l.credit) > 0).toList();
    if (dangling.isNotEmpty) { _snack('A line has an amount but no account selected — pick an account or clear the amount.'); return; }
    if (post) {
      final pDr = valid.fold<double>(0, (s, l) => s + l.debit);
      final pCr = valid.fold<double>(0, (s, l) => s + l.credit);
      if (pDr <= 0 || (pDr - pCr).abs() >= 0.005) { _snack('Debits must equal credits to post'); return; }
    }
    final orgId = _orgId; if (orgId == null) { _snack('Not authenticated'); return; }
    final bid = _branchId ?? ''; final userId = ref.read(currentUserProvider)?.id ?? '';
    final apId = 'coa_' + orgId + '_2110';   // Accounts Payable control account
    final arId = 'coa_' + orgId + '_1210';   // Accounts Receivable control account
    setState(() => _saving = true);
    try {
      final client = Supabase.instance.client;
      final dateStr = DateFormat('yyyy-MM-dd').format(_date);
      final newSt   = post ? 'posted' : 'draft';
      final nar     = _narCtrl.text.trim();
      final wasNew  = _current == null;
      String eId, eNum;
      if (wasNew) {
        // Number from the highest existing suffix, not the row count — count+1
        // reuses a number after any delete.
        final yr = DateTime.now().year.toString();
        final ex = await client.from('journal_entries').select('entry_number')
            .eq('org_id', orgId).eq('reference_type', 'opening_jv').like('entry_number', '${await VoucherPrefix.of(orgId)}OJV-$yr-%');
        int mx = 0;
        for (final r in (ex as List)) {
          final n = int.tryParse((r['entry_number'] as String? ?? '').split('-').last) ?? 0;
          if (n > mx) mx = n;
        }
        eNum = '${await VoucherPrefix.of(orgId)}OJV-$yr-${(mx + 1).toString().padLeft(4, '0')}';
        eId  = 'ojv_' + DateTime.now().millisecondsSinceEpoch.toString();
      } else {
        eId  = _current!['id'] as String; eNum = _current!['entry_number'] as String? ?? '';
      }
      // Persist through the ATOMIC, balance-guarded server writer
      // save_journal_entry (one transaction: upsert header, replace lines, RAISE
      // on post if debits != credits). Replaces the old insert-header-then-
      // insert-each-line loop that could half-write an unbalanced entry.
      final entryJson = <String, dynamic>{
        'id': eId, 'org_id': orgId, 'branch_id': bid,
        'entry_number': eNum, 'entry_date': dateStr,
        'description': nar.isEmpty ? eNum : nar,
        'reference_type': 'opening_jv', 'reference_id': eId, 'reference_number': eNum,
        'status': newSt, 'is_system_generated': false, 'created_by': userId,
      };
      final linesJson = <Map<String, dynamic>>[];
      for (var i = 0; i < valid.length; i++) {
        final l = valid[i];
        final isParty = l.accountType == 'supplier' || l.accountType == 'customer';
        // Supplier advances live on 1420 (Advances to Suppliers); keep them there
        // on re-save instead of folding them into the AP control.
        final keepAdv = l.accountType == 'supplier' && (l.glAccountId ?? '').endsWith('_1420');
        final glAcc   = keepAdv ? l.glAccountId
                      : l.accountType == 'supplier' ? apId
                      : l.accountType == 'customer' ? arId
                      : l.accountId;
        linesJson.add({
          'account_id': glAcc,
          'account_type': l.accountType,
          'account_name': l.accountName,
          'party_id': isParty ? l.accountId : null,
          'debit': l.debit, 'credit': l.credit,
          'description': l.descCtrl.text.trim(), 'line_order': i + 1,
        });
      }
      // Safety net: never let a re-save silently strip a vendor/customer link.
      // If the saved version had party-linked lines and this save would replace
      // them with bare AP/AR control lines (no party), refuse.
      if (!wasNew) {
        final oldRows = await client.from('journal_lines').select('party_id, account_id, debit, credit').eq('entry_id', eId);
        final oldParties = <String>{for (final r in (oldRows as List)) if (r['party_id'] != null) r['party_id'] as String};
        final newParties = <String>{for (final j in linesJson) if (j['party_id'] != null) j['party_id'] as String};
        final lost = oldParties.difference(newParties);
        final bareCtrl = linesJson.where((j) => j['party_id'] == null &&
            ['_2110', '_1210', '_1420'].any((sfx) => (j['account_id'] as String? ?? '').endsWith(sfx))).length;
        if (lost.isNotEmpty && bareCtrl > 0) {
          throw 'Not saved: ${lost.length} vendor/customer link(s) would be lost — $bareCtrl line(s) now post to Accounts Payable/Receivable with no party. Pick the vendor/customer on those lines, then save again.';
        }
      }
      await client.rpc('save_journal_entry', params: {'p_entry': entryJson, 'p_lines': linesJson});
      final updated = await client.from('journal_entries').select().eq('id', eId).single();
      if (mounted) setState(() { _current = updated; _status = newSt; });
      if (wasNew) _logAudit('created', notes: 'Total Dr: ' + money(_totalDr) + '  •  ' + valid.length.toString() + ' lines');
      if (post)   _logAudit('posted',  notes: 'Total Dr: ' + money(_totalDr) + '  •  ' + valid.length.toString() + ' lines');
      _snack(post ? 'Opening Journal ' + eNum + ' posted ✓' : 'Draft saved');
      await _loadVouchers();
    } catch (e) { _snack('Save failed: ' + e.toString()); }
    if (mounted) setState(() => _saving = false);
  }

  Future<void> _delete() async {
    if (_current == null) return;
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Delete Opening Journal?'),
      content: const Text('This removes all GL lines and cannot be undone.'),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.pop(ctx, true), style: ElevatedButton.styleFrom(backgroundColor: Colors.red), child: const Text('Delete'))],
    ));
    if (ok != true) return;
    try {
      final id = _current!['id'] as String;
      await Supabase.instance.client.from('journal_lines').delete().eq('entry_id', id);
      await Supabase.instance.client.from('journal_entries').delete().eq('id', id);
      _snack('Deleted'); _newVoucher(); await _loadVouchers();
    } catch (e) { _snack('Delete failed: ' + e.toString()); }
  }

  Future<void> _unlockVoucher() async {
    if (_current == null) return;
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Unlock Voucher?'),
      content: const Text('This will set the voucher back to Draft and allow editing.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.pop(ctx, true), style: ElevatedButton.styleFrom(backgroundColor: Colors.orange), child: const Text('Unlock')),
      ],
    ));
    if (ok != true || !mounted) return;
    try {
      await Supabase.instance.client.from('journal_entries').update({'status': 'draft'}).eq('id', _current!['id'] as String);
      setState(() { _status = 'draft'; _current = {..._current!, 'status': 'draft'}; });
      _logAudit('unlocked', notes: 'Voucher reopened for editing');
      _snack('Voucher unlocked for editing');
    } catch (e) { _snack('Failed: ' + e.toString()); }
  }

  // ── Audit trail ────────────────────────────────────────────────
  Future<void> _loadAudit(String entryId) async {
    try {
      final rows = await Supabase.instance.client.from('jv_audit_trail').select().eq('entry_id', entryId).order('performed_at');
      if (mounted) setState(() => _auditTrail = List<Map<String,dynamic>>.from(rows));
    } catch (_) {}
    // What was actually changed: the lines each save replaced, and the lines now.
    try {
      final h = await Supabase.instance.client.rpc('jv_line_history', params: {'p_entry': entryId});
      final cur = await Supabase.instance.client.from('journal_lines')
          .select('account_id, account_name, party_id, description, debit, credit, line_order')
          .eq('entry_id', entryId).order('line_order');
      if (mounted) {
        setState(() {
        _lineHistory = [for (final r in (h as List? ?? [])) Map<String,dynamic>.from(r as Map)];
        _curLines = List<Map<String,dynamic>>.from(cur as List);
      });
      }
    } catch (_) {}
  }

  Future<void> _logAudit(String action, {String? notes}) async {
    if (_current == null) return;
    final userId = ref.read(currentUserProvider)?.id;
    final userName = ref.read(currentUserProvider)?.name ?? '';
    try {
      await Supabase.instance.client.from('jv_audit_trail').insert({
        'id': 'aud_${action}_${DateTime.now().microsecondsSinceEpoch}_${_auditSeq++}',
        'entry_id': _current!['id'] as String,
        'action': action,
        'performed_by': userId,
        'performed_by_name': userName,
        'performed_at': DateTime.now().toUtc().toIso8601String(),
        'notes': notes,
      });
      await _loadAudit(_current!['id'] as String);
    } catch (_) { /* the history note is best-effort; never interrupt the user */ }
  }

  static double _n(dynamic v) => (v is num) ? v.toDouble() : (double.tryParse('${v ?? ''}') ?? 0);
  static String _amt(Map r) {
    final d = _n(r['debit']), c = _n(r['credit']);
    return d > 0 ? 'Dr ${money(d)}' : (c > 0 ? 'Cr ${money(c)}' : '0');
  }

  /// Plain-words list of what differs between two sets of lines.
  List<String> _diffLines(List<Map> before, List<Map> after) {
    int ord(Map r) => _n(r['line_order']).toInt();
    final bs = [...before]..sort((x, y) => ord(x).compareTo(ord(y)));
    final as_ = [...after]..sort((x, y) => ord(x).compareTo(ord(y)));
    Map<String, Map> keyed(List<Map> rows) {
      final seen = <String, int>{}; final m = <String, Map>{};
      for (final r in rows) {
        final base = '${r['party_id'] ?? r['account_id'] ?? ''}';
        final n = seen[base] = (seen[base] ?? 0) + 1;
        m['$base#$n'] = r;
      }
      return m;
    }
    final b = keyed(bs), a = keyed(as_);
    String name(Map r) {
      final n = '${r['account_name'] ?? ''}'.trim();
      return n.isEmpty ? '${r['party_id'] ?? r['account_id'] ?? 'Line'}' : n;
    }
    final out = <String>[];
    final tb = bs.fold<double>(0, (t, r) => t + _n(r['debit']));
    final ta = as_.fold<double>(0, (t, r) => t + _n(r['debit']));
    out.add((tb - ta).abs() < 0.005 ? 'Total Dr unchanged: ${money(ta)}' : 'Total Dr: ${money(tb)} → ${money(ta)}  (${ta > tb ? '+' : '-'}${money((ta - tb).abs())})');
    for (final k in a.keys) {
      final n = a[k]!; final o = b[k];
      if (o == null) { out.add('Added: ${name(n)}  ${_amt(n)}'); continue; }
      final parts = <String>[];
      if (_amt(o) != _amt(n)) parts.add('${_amt(o)} → ${_amt(n)}');
      if ('${o['description'] ?? ''}'.trim() != '${n['description'] ?? ''}'.trim()) {
        parts.add('note "${'${o['description'] ?? ''}'.trim()}" → "${'${n['description'] ?? ''}'.trim()}"');
      }
      if ('${o['account_id'] ?? ''}' != '${n['account_id'] ?? ''}') parts.add('posting account changed');
      if (parts.isNotEmpty) out.add('Changed: ${name(n)}  ${parts.join('; ')}');
    }
    for (final k in b.keys) {
      if (!a.containsKey(k)) out.add('Removed: ${name(b[k]!)}  ${_amt(b[k]!)}');
    }
    return out;
  }

  String _stamp(DateTime? t) => t == null ? '' : t.toUtc().toIso8601String().substring(0, 16).replaceAll('T', ' ');

  void _showAuditTrail() {
    // One timeline: the audit notes plus "lines changed" blocks built from history.
    final items = <Map<String, dynamic>>[];
    for (final e in _auditTrail) {
      items.add({'t': DateTime.tryParse('${e['performed_at'] ?? ''}')?.toUtc(), 'audit': e});
    }
    final batches = <String, List<Map<String, dynamic>>>{};
    final byWho = <String, String>{};
    for (final h in _lineHistory) {
      final k = '${h['removed_at']}';
      (batches[k] ??= []).add(Map<String, dynamic>.from((h['line'] as Map?) ?? {}));
      if ('${h['by'] ?? ''}'.isNotEmpty) byWho[k] = '${h['by']}';
    }
    final keys = batches.keys.toList()..sort();
    for (var i = 0; i < keys.length; i++) {
      final before = batches[keys[i]]!;
      final after = i + 1 < keys.length ? batches[keys[i + 1]]! : _curLines;
      final diff = _diffLines(before, after);
      items.add({'t': DateTime.tryParse(keys[i])?.toUtc(), 'changes': diff, 'by': byWho[keys[i]]});
    }
    items.sort((x, y) {
      final a = x['t'] as DateTime?, b = y['t'] as DateTime?;
      if (a == null || b == null) return 0;
      return b.compareTo(a); // newest first
    });
    showDialog(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Audit Trail'),
      content: SizedBox(width: 560, height: 460, child: items.isEmpty
          ? const Padding(padding: EdgeInsets.symmetric(vertical: 8), child: Text('No audit records yet.', style: TextStyle(color: AppTheme.textSecondary)))
          : ListView.separated(
              itemCount: items.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (_, i) {
                final it = items[i];
                final at = _stamp(it['t'] as DateTime?);
                if (it['changes'] != null) {
                  final lines = it['changes'] as List<String>;
                  final by = it['by'] as String?;
                  return Padding(padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Padding(padding: EdgeInsets.only(right: 12, top: 2), child: Icon(Icons.edit_note, size: 20, color: Colors.indigo)),
                    Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      const Text('LINES CHANGED', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                      Text('${by != null ? '$by  •  ' : ''}$at', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                      const SizedBox(height: 4),
                      for (final l in lines) Padding(padding: const EdgeInsets.only(bottom: 2), child: SelectableText(l, style: const TextStyle(fontSize: 11.5))),
                    ])),
                  ]));
                }
                final e = it['audit'] as Map<String, dynamic>;
                final act = e['action'] as String? ?? '';
                final who = e['performed_by_name'] as String? ?? 'Unknown';
                final notes = e['notes'] as String? ?? '';
                return Padding(padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Padding(padding: const EdgeInsets.only(right: 12, top: 2), child: Icon(_auditIcon(act), size: 20, color: _auditColor(act))),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(act.toUpperCase(), style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                    Text('$who  •  $at', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                    if (notes.isNotEmpty) Text(notes, style: const TextStyle(fontSize: 11.5)),
                  ])),
                ]));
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

  void _print() {
    if (_current == null) { _snack('Save the voucher first'); return; }
    final lines = _lines.where((l) => l.accountId != null && (l.debit + l.credit) > 0).toList();
    final rawPostedAt = _current!['posted_at'] as String?;
    final postedInfo = rawPostedAt != null
        ? rawPostedAt.replaceAll('T', ' ').substring(0, rawPostedAt.length > 16 ? 16 : rawPostedAt.length)
        : '_______________';
    final htmlStr = '''<!DOCTYPE html><html><head><meta charset="UTF-8"><title>Opening Journal</title><style>@page{margin:0}
      body{font-family:Arial,sans-serif;padding:20px;color:#333}h2{text-align:center;color:#1a56db;margin-bottom:4px}
      table{width:100%;border-collapse:collapse;margin-top:14px}th,td{border:1px solid #ddd;padding:8px;text-align:left}
      th{background:#f0f4ff;font-weight:600}.total{font-weight:700}.num{text-align:right}
      .meta td{border:none;font-size:11px;padding:1px 10px 1px 0}
      .footer{margin-top:40px;display:flex;justify-content:space-between;font-size:12px}
      @media print{.no-print{display:none}@page{margin:0}body{padding:15mm 20mm}}
    </style></head><body>
    <div class="no-print" style="margin-bottom:16px"><button onclick="window.print()">Print</button></div>
    <h2>Opening Journal</h2>
    <table class="meta" style="border:none;margin-bottom:5px"><tr>
      <td><b>Voucher#:</b> ${_current!['entry_number'] ?? ''}</td>
      <td><b>Date:</b> ${DateFormat('dd MMM yyyy').format(_date)}</td>
      <td><b>Status:</b> ${_status.toUpperCase()}</td>
    </tr><tr><td colspan="3"><b>Narration:</b> ${_narCtrl.text}</td></tr></table>
    <table><thead><tr><th style="width:30px">#</th><th>Account</th><th>Description</th><th class="num" style="width:120px">Debit</th><th class="num" style="width:120px">Credit</th></tr></thead><tbody>
    ${lines.asMap().entries.map((e) => '<tr><td>${e.key + 1}</td><td>${e.value.accountName}</td><td>${e.value.descCtrl.text}</td><td class="num">${e.value.debit > 0 ? money(e.value.debit) : ''}</td><td class="num">${e.value.credit > 0 ? money(e.value.credit) : ''}</td></tr>').join()}
    </tbody><tfoot><tr><td colspan="3" class="total num">Total:</td><td class="total num">${money(_totalDr)}</td><td class="total num">${money(_totalCr)}</td></tr></tfoot></table>
    <div class="footer"><div>Prepared by: _______________</div><div>Approved by: _______________</div><div>Posted: $postedInfo</div></div>
    </body></html>''';
    final blob = html.Blob([htmlStr], 'text/html;charset=utf-8');
    final url = html.Url.createObjectUrlFromBlob(blob);
    html.window.open(url, '_blank');
  }

  @override Widget build(BuildContext context) {
    final fmt = const MoneyFmt();
    final access = ref.watch(accessSyncProvider);
    final accessReady = access != null && access.role != null;
    final canAdd = access?.canAddDoc('opening_jv') ?? false;
    final canEdit = access?.canEditDoc('opening_jv') ?? false;
    final canDeleteJv = access?.canDelete() ?? false;
    final canWrite = _current == null ? canAdd : (canAdd || canEdit);
    final editable = !_isLocked && canWrite;
    final filtered = _listSearch.isEmpty ? _vouchers : _vouchers.where((v) {
      return matchesQuery('${v['entry_number'] ?? ''} ${v['description'] ?? ''}', _listSearch);
    }).toList();

    return Container(color: AppTheme.background, child: Row(children: [
      if (_drawerOpen) Container(width: 300,
        decoration: const BoxDecoration(color: Colors.white, border: Border(right: BorderSide(color: AppTheme.border))),
        child: Column(children: [
          Container(padding: const EdgeInsets.fromLTRB(10,10,10,8),
            decoration: const BoxDecoration(color: Colors.white, border: Border(bottom: BorderSide(color: AppTheme.border))),
            child: Column(children: [
              Row(children: [
                const Expanded(child: Text('Opening Journals', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700))),
                if (!accessReady) const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                else if (canAdd) ElevatedButton.icon(icon: const Icon(Icons.add, size: 13), label: const Text('New', style: TextStyle(fontSize: 11)),
                  style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4), minimumSize: Size.zero),
                  onPressed: _newVoucher),
              ]),
              const SizedBox(height: 8),
              TextField(decoration: const InputDecoration(hintText: 'Search...', prefixIcon: Icon(Icons.search, size: 15), isDense: true),
                onChanged: (v) => setState(() => _listSearch = v)),
            ])),
          Expanded(child: _loadingList ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
            : filtered.isEmpty ? const Center(child: BranchEmptyHint('No vouchers', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)))
            : VoucherSortedList(items: filtered, builder: (vsRows) => ListView.builder(itemCount: vsRows.length, itemBuilder: (_, i) {
                final v = vsRows[i]; final sel = _current?['id'] == v['id']; final posted = v['status'] == 'posted';
                return GestureDetector(
                  onSecondaryTapDown: (d) => _showCtxMenu(d.globalPosition, v),
                  child: InkWell(onTap: () => _loadVoucher(v), child: Container(
                    color: sel ? AppTheme.primary.withOpacity(0.07) : null,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Row(children: [
                        Expanded(child: Text(v['entry_number'] as String? ?? '', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: sel ? AppTheme.primary : AppTheme.textPrimary))),
                        Container(padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                          decoration: BoxDecoration(color: (posted ? Colors.green : Colors.orange).withOpacity(0.1), borderRadius: BorderRadius.circular(3)),
                          child: Text(posted ? 'Posted' : 'Draft', style: TextStyle(fontSize: 9, color: posted ? Colors.green : Colors.orange, fontWeight: FontWeight.w700))),
                      ]),
                      Text([
                        v['entry_date'] as String? ?? '',
                        _branchNames[v['branch_id'] as String? ?? ''] ?? '',
                      ].where((s) => s.isNotEmpty).join('  ·  '),
                          style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
                      Text(v['description'] as String? ?? '', style: TextStyle(fontSize: 11, color: sel ? AppTheme.primary : AppTheme.textSecondary), overflow: TextOverflow.ellipsis),
                    ]),
                  )));
              }))),
        ])),

      Expanded(child: Column(children: [
        Container(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: const BoxDecoration(color: Colors.white, border: Border(bottom: BorderSide(color: AppTheme.border))),
          child: Row(children: [
            IconButton(icon: Icon(_drawerOpen ? Icons.chevron_left : Icons.chevron_right, size: 18), onPressed: () => setState(() => _drawerOpen = !_drawerOpen), padding: EdgeInsets.zero, visualDensity: VisualDensity.compact),
            const SizedBox(width: 8),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(_current?['entry_number'] as String? ?? 'New Opening Journal', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
              if (_current != null) Text(_isLocked ? '🔒 Posted & Locked' : '✏️ Draft', style: TextStyle(fontSize: 10, color: _isLocked ? Colors.green : Colors.orange, fontWeight: FontWeight.w600)),
            ])),
            if (_current != null) IconButton(icon: const Icon(Icons.history_outlined, size: 20), onPressed: _showAuditTrail, tooltip: 'Audit Trail'),
            if (_current != null) IconButton(icon: const Icon(Icons.print_outlined, size: 20), onPressed: _print, tooltip: 'Print'),
            if (_current != null && canDeleteJv) IconButton(icon: const Icon(Icons.delete_outline, size: 20, color: Colors.red), onPressed: _delete, tooltip: 'Delete'),
            const SizedBox(width: 8),
            if (!_isLocked && canWrite) ...[
              OutlinedButton(onPressed: _saving ? null : () => _save(post: false), child: const Text('Save Draft', style: TextStyle(fontSize: 12))),
              const SizedBox(width: 8),
              ElevatedButton.icon(
                icon: _saving ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)) : const Icon(Icons.check_circle_outline, size: 16),
                label: const Text('Post'),
                style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10)),
                onPressed: (_canPost && !_saving) ? () => _save(post: true) : null),
            ],
            if (_isLocked) Row(mainAxisSize: MainAxisSize.min, children: [
              Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8), decoration: BoxDecoration(color: Colors.green.withOpacity(0.1), borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.green.withOpacity(0.3))),
                child: const Row(children: [Icon(Icons.lock, size: 14, color: Colors.green), SizedBox(width: 4), Text('Posted', style: TextStyle(color: Colors.green, fontWeight: FontWeight.w700, fontSize: 13))])),
              if (canEdit) const SizedBox(width: 8),
              if (canEdit) OutlinedButton.icon(icon: const Icon(Icons.lock_open_outlined, size: 14), label: const Text('Unlock', style: TextStyle(fontSize: 12)), onPressed: _unlockVoucher,
                style: OutlinedButton.styleFrom(foregroundColor: Colors.orange, side: const BorderSide(color: Colors.orange), padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8))),
            ]),
          ])),
        Expanded(child: !accessReady
          ? const Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
              SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)),
              SizedBox(height: 10),
              Text('Checking access...', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
            ]))
          : SingleChildScrollView(padding: const EdgeInsets.all(20), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            SizedBox(width: 160, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Voucher No.', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
              const SizedBox(height: 4),
              Text(_current?['entry_number'] as String? ?? '(auto)', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: AppTheme.primary)),
            ])),
            const SizedBox(width: 20),
            SizedBox(width: 170, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Date *', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
              const SizedBox(height: 4),
              InkWell(onTap: !editable ? null : () async {
                final d = await showDatePicker(context: context, initialDate: _date, firstDate: DateTime(2020), lastDate: DateTime(2100));
                if (d != null) setState(() { _date = d; _dateCtrl.text = DateFormat('dd MMM yyyy').format(d); });
              }, child: Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(border: Border.all(color: const Color(0xFFBDBDBD)), borderRadius: BorderRadius.circular(6)),
                child: Row(children: [const Icon(Icons.calendar_today, size: 13, color: AppTheme.textSecondary), const SizedBox(width: 6), Text(DateFormat('dd MMM yyyy').format(_date), style: const TextStyle(fontSize: 13))]))),
            ])),
            const SizedBox(width: 20),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Narration', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
              const SizedBox(height: 4),
              TextField(controller: _narCtrl, enabled: editable,
                decoration: InputDecoration(hintText: 'Enter narration...', isDense: true, contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(6), borderSide: const BorderSide(color: Color(0xFFBDBDBD))),
                  enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(6), borderSide: const BorderSide(color: Color(0xFFBDBDBD))))),
            ])),
          ]),
          const SizedBox(height: 20),
          if (_loadingMaster) const Padding(padding: EdgeInsets.only(bottom: 10), child: Row(children: [SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)), SizedBox(width: 8), Text('Loading accounts...', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary))])),
          Container(decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)), child: Column(children: [
            Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: const BoxDecoration(color: AppTheme.background, borderRadius: BorderRadius.vertical(top: Radius.circular(10))),
              child: const Row(children: [
                SizedBox(width: 30, child: Text('#', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
                Expanded(flex: 5, child: Text('Account / Party', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
                SizedBox(width: 8),
                Expanded(flex: 3, child: Text('Description', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
                SizedBox(width: 8),
                SizedBox(width: 120, child: Text('Debit (Dr)', textAlign: TextAlign.right, style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
                SizedBox(width: 8),
                SizedBox(width: 120, child: Text('Credit (Cr)', textAlign: TextAlign.right, style: TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600))),
                SizedBox(width: 30),
              ])),
            ..._lineRows(editable),
            if (editable) Padding(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: TextButton.icon(icon: const Icon(Icons.add, size: 14), label: const Text('Add Line', style: TextStyle(fontSize: 12)), onPressed: _addLine)),
            Container(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: _balanced && _totalDr > 0 ? Colors.green.withOpacity(0.05) : (_totalDr > 0 ? Colors.red.withOpacity(0.04) : AppTheme.background),
                border: const Border(top: BorderSide(color: AppTheme.border)),
                borderRadius: const BorderRadius.vertical(bottom: Radius.circular(10))),
              child: Row(children: [
                const Expanded(child: SizedBox()),
                SizedBox(width: 120, child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  const Text('Total Dr', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
                  Text(fmt.format(_totalDr), style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800))])),
                const SizedBox(width: 16),
                SizedBox(width: 120, child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  const Text('Total Cr', style: TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
                  Text(fmt.format(_totalCr), style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800))])),
                SizedBox(width: 46, child: Center(child: _totalDr > 0
                  ? (_balanced ? const Tooltip(message: 'Balanced', child: Icon(Icons.check_circle, color: Colors.green, size: 20))
                      : const Tooltip(message: 'Unbalanced', child: Icon(Icons.error, color: Colors.red, size: 20)))
                  : const SizedBox())),
              ])),
          ])),
          if (_totalDr > 0 && !_balanced) Padding(padding: const EdgeInsets.only(top: 10),
            child: Container(padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(color: Colors.red.shade50, borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.red.shade200)),
              child: Row(children: [
                Icon(Icons.warning_amber_rounded, size: 16, color: Colors.red.shade700), const SizedBox(width: 10),
                Text('Difference: ' + fmt.format((_totalDr - _totalCr).abs()) + ' — must be 0 to post',
                  style: TextStyle(fontSize: 12, color: Colors.red.shade700, fontWeight: FontWeight.w600)),
              ]))),
        ]))),
      ])),
    ]));
  }
}

class _JvLineWidget extends StatefulWidget {
  final _JvLine line; final int lineNum;
  final List<Map<String,dynamic>> Function(String) filterFn;
  final bool locked; final bool autoFocus;
  final VoidCallback onRemove, onNextLine, onChanged;
  const _JvLineWidget({super.key, required this.line, required this.lineNum, required this.filterFn,
    required this.locked, required this.onRemove, required this.onNextLine, required this.onChanged, this.autoFocus = false});
  @override State<_JvLineWidget> createState() => _JvLineWidgetState();
}

class _JvLineWidgetState extends State<_JvLineWidget> {
  bool _showDrop = false; String _q = '';
  final _accFocus = FocusNode(); final _descFocus = FocusNode();
  final _debitFocus = FocusNode(); final _creditFocus = FocusNode();
  final _accCtrl = TextEditingController();

  @override void initState() {
    super.initState();
    _accCtrl.text = widget.line.accountName;
    _accFocus.addListener(() { if (!_accFocus.hasFocus) Future.delayed(const Duration(milliseconds: 160), () { if (mounted && !_accFocus.hasFocus) setState(() => _showDrop = false); }); });
    if (widget.autoFocus) WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _accFocus.requestFocus(); });
  }
  @override void dispose() { _accFocus.dispose(); _descFocus.dispose(); _debitFocus.dispose(); _creditFocus.dispose(); _accCtrl.dispose(); super.dispose(); }

  Color _typeColor(String t) {
    switch (t) {
      case 'supplier': return Colors.blue;
      case 'customer': return Colors.purple;
      case 'asset': return Colors.blue;
      case 'liability': return Colors.red;
      case 'equity': return Colors.purple;
      case 'revenue': return Colors.green;
      case 'expense': return Colors.orange;
      default: return AppTheme.primary;
    }
  }

  void _pick(Map<String,dynamic> a) {
    widget.line.accountId = a['id'] as String?;
    widget.line.accountName = a['label'] as String? ?? '';
    widget.line.accountType = a['type'] as String? ?? 'coa';
    _accCtrl.text = widget.line.accountName;
    setState(() { _showDrop = false; _q = ''; });
    widget.onChanged();
    _descFocus.requestFocus();
  }

  @override Widget build(BuildContext context) {
    final filtered = widget.filterFn(_q);
    final l = widget.line;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
      decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border.withOpacity(0.4)))),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SizedBox(width: 30, child: Padding(padding: const EdgeInsets.only(top: 8), child: Text('${widget.lineNum}', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)))),
        Expanded(flex: 5, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          TextField(controller: _accCtrl, focusNode: _accFocus, enabled: !widget.locked,
            decoration: InputDecoration(hintText: 'Search account, supplier, customer...', isDense: true, contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
              border: OutlineInputBorder(borderSide: BorderSide(color: l.accountId != null ? Colors.green : const Color(0xFFE0E0E0))),
              enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: l.accountId != null ? Colors.green : const Color(0xFFE0E0E0))),
              suffixIcon: l.accountId != null ? const Icon(Icons.check_circle, size: 14, color: Colors.green) : null),
            style: const TextStyle(fontSize: 12),
            onChanged: (v) { setState(() { _q = v; _showDrop = true; }); if (v != l.accountName) { l.accountId = null; l.accountName = v; l.accountType = 'coa'; widget.onChanged(); } },
            onTap: () => setState(() { _q = _accCtrl.text == l.accountName ? '' : _accCtrl.text; _showDrop = true; }),
            onSubmitted: (_) { if (filtered.isNotEmpty) _pick(filtered.first); }),
          if (_showDrop && filtered.isNotEmpty) Container(constraints: const BoxConstraints(maxHeight: 200), margin: const EdgeInsets.only(top: 2),
            decoration: BoxDecoration(color: Colors.white, border: Border.all(color: AppTheme.border), borderRadius: BorderRadius.circular(6), boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.08), blurRadius: 8)]),
            child: ListView(shrinkWrap: true, children: filtered.map((a) {
              final t = a['type'] as String? ?? 'coa';
              final c = _typeColor(t == 'coa' ? (a['account_type'] as String? ?? '') : t);
              return InkWell(onTap: () => _pick(a), child: Padding(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6), child: Row(children: [
                Container(padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1), decoration: BoxDecoration(color: c.withOpacity(0.1), borderRadius: BorderRadius.circular(3)),
                  child: Text(a['sub'] as String? ?? t, style: TextStyle(fontSize: 9, color: c, fontWeight: FontWeight.w700))),
                const SizedBox(width: 6),
                Expanded(child: Tooltip(message: a['label'] as String? ?? '', waitDuration: const Duration(milliseconds: 400), child: Text(a['label'] as String? ?? '', style: const TextStyle(fontSize: 12), softWrap: true, maxLines: 2, overflow: TextOverflow.ellipsis))),
              ])));
            }).toList())),
        ])),
        const SizedBox(width: 8),
        Expanded(flex: 3, child: TextField(controller: l.descCtrl, focusNode: _descFocus, enabled: !widget.locked,
          decoration: const InputDecoration(hintText: 'Note', isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 7),
            border: OutlineInputBorder(borderSide: BorderSide(color: Color(0xFFE0E0E0))),
            enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: Color(0xFFE0E0E0)))),
          style: const TextStyle(fontSize: 12), textInputAction: TextInputAction.next,
          onSubmitted: (_) => _debitFocus.requestFocus())),
        const SizedBox(width: 8),
        SizedBox(width: 120, child: TextField(controller: l.debitCtrl, focusNode: _debitFocus, enabled: !widget.locked, textAlign: TextAlign.right,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
          decoration: InputDecoration(hintText: '—', isDense: true, contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
            filled: l.debit > 0, fillColor: Colors.blue.withOpacity(0.04),
            border: const OutlineInputBorder(borderSide: BorderSide(color: Color(0xFFE0E0E0))),
            enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: l.debit > 0 ? Colors.blue.shade300 : const Color(0xFFE0E0E0)))),
          style: const TextStyle(fontSize: 12),
          onChanged: (v) { if (v.isNotEmpty && (double.tryParse(v) ?? 0) > 0) l.creditCtrl.clear(); widget.onChanged(); },
          onSubmitted: (_) => widget.onNextLine())),
        const SizedBox(width: 8),
        SizedBox(width: 120, child: TextField(controller: l.creditCtrl, focusNode: _creditFocus, enabled: !widget.locked, textAlign: TextAlign.right,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
          decoration: InputDecoration(hintText: '—', isDense: true, contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
            filled: l.credit > 0, fillColor: Colors.orange.withOpacity(0.04),
            border: const OutlineInputBorder(borderSide: BorderSide(color: Color(0xFFE0E0E0))),
            enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: l.credit > 0 ? Colors.orange.shade300 : const Color(0xFFE0E0E0)))),
          style: const TextStyle(fontSize: 12),
          onChanged: (v) { if (v.isNotEmpty && (double.tryParse(v) ?? 0) > 0) l.debitCtrl.clear(); widget.onChanged(); },
          onSubmitted: (_) => widget.onNextLine())),
        SizedBox(width: 30, child: widget.locked ? const SizedBox() : IconButton(
          icon: const Icon(Icons.close, size: 14, color: Colors.red), onPressed: widget.onRemove,
          padding: EdgeInsets.zero, visualDensity: VisualDensity.compact)),
      ]),
    );
  }
}
