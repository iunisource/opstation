import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/layout/main_layout.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';
import '../../../core/widgets/saving_overlay.dart';
import '../../auth/auth_controller.dart';
import '../services/voucher_prefix.dart';

/// Post Incentives: the month-end run. Works out each dealer's incentive for a month (same calculation
/// as the Dealer Incentive Report) and posts ONE journal voucher for the whole run: a debit to the chosen
/// expense account and a credit line per dealer, which reduces what the dealer owes.
/// A run is recorded in incentive_runs (SQL 535); a dealer counts as posted only while its JV is not voided.
class ErpPostIncentivesScreen extends ConsumerStatefulWidget {
  const ErpPostIncentivesScreen({super.key});
  @override
  ConsumerState<ErpPostIncentivesScreen> createState() => _State();
}

class _Dealer {
  final String cid, code, name;
  double eligible = 0, incentive = 0;
  final Set<String> schemes = {};
  _Dealer(this.cid, this.code, this.name);
  double get pct => eligible > 0 ? incentive / eligible * 100 : 0;
  int get cents => (incentive * 100).round();
}

class _Ln {
  final String cid, pid, date;
  final double amt;
  _Ln(this.cid, this.pid, this.amt, this.date);
}

class _State extends ConsumerState<ErpPostIncentivesScreen> {
  final _money = NumberFormat('#,##0');
  final _pctFmt = NumberFormat('0.##');
  final _dmy = DateFormat('dd/MM/yyyy');

  bool _loading = true, _running = false, _saving = false;
  String? _orgId;

  final Map<String, Map<String, dynamic>> _customers = {};
  final Map<String, String> _prodMainGroup = {}; // product id -> main group
  List<Map<String, dynamic>> _branches = [];
  List<Map<String, dynamic>> _accounts = []; // postable expense accounts: id, label, account_type, name

  late List<DateTime> _months;
  late DateTime _month;
  String _branch = 'accum';
  String? _accountId;
  late DateTime _date;
  final _search = TextEditingController();

  List<_Dealer> _rows = [];
  final Set<String> _selected = {};
  final Map<String, String> _posted = {}; // customer id -> JV number (only while that JV is not voided)
  final Map<String, String> _pending = {}; // customer id -> JV number waiting for admin approval (org.jv_approve_flow)
  bool _approveFlow = false; // org.jv_approve_flow: only an admin may post a JV; others submit it for approval
  bool get _isAdmin {
    final r = ref.read(currentUserProvider)?.role;
    return r == WebUserRole.admin || r == WebUserRole.masterAdmin || r == WebUserRole.superAdmin;
  }
  List<Map<String, dynamic>> _runJvs = []; // JVs posted for this month: number, total, dealers, voided

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _months = [for (var i = 0; i < 18; i++) DateTime(now.year, now.month - i, 1)];
    _month = _months.first;
    _date = _monthEnd(_month);
    _search.addListener(() => setState(() {}));
    _loadRefs();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  DateTime _monthEnd(DateTime m) => DateTime(m.year, m.month + 1, 0);
  String _ymd(DateTime d) => DateFormat('yyyy-MM-dd').format(d);
  String get _period => DateFormat('yyyy-MM').format(_month);
  String get _monthLabel => DateFormat('MMMM yyyy').format(_month);
  double _d(dynamic v) => v == null ? 0.0 : (v as num).toDouble();
  void _snack(String m) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  Future<List<Map<String, dynamic>>> _all(Future Function(int from, int to) page) async {
    final out = <Map<String, dynamic>>[];
    for (var from = 0; from < 1000000; from += 1000) {
      final r = await page(from, from + 999) as List;
      for (final e in r) { out.add(Map<String, dynamic>.from(e as Map)); }
      if (r.length < 1000) break;
    }
    return out;
  }

  List<List<T>> _chunk<T>(List<T> l, int n) => [for (var i = 0; i < l.length; i += n) l.sublist(i, i + n > l.length ? l.length : i + n)];

  Future<void> _loadRefs() async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) { setState(() => _loading = false); return; }
    _orgId = orgId;
    try {
      final c = Supabase.instance.client;
      final custs = await _all((a, b) => c.from('customers').select('id, shop_name, code, group_name').eq('org_id', orgId).order('id').range(a, b));
      final stops = await _all((a, b) => c.from('route_stops').select('route_id, customer_id').eq('org_id', orgId).order('route_id').order('customer_id').range(a, b));
      final routeIds = <String, Set<String>>{};
      for (final s in stops) { (routeIds['${s['customer_id']}'] ??= <String>{}).add('${s['route_id']}'); }
      _customers.clear();
      for (final r in custs) {
        r['route_ids'] = routeIds['${r['id']}'] ?? <String>{};
        _customers['${r['id']}'] = r;
      }
      final prods = await _all((a, b) => c.from('products').select('id, product_main_group').eq('org_id', orgId).order('id').range(a, b));
      _prodMainGroup.clear();
      for (final p in prods) { _prodMainGroup['${p['id']}'] = '${p['product_main_group'] ?? ''}'.trim(); }
      try {
        final cfg = await c.from('app_config').select('key,value').eq('org_id', orgId).eq('key', 'org.jv_approve_flow');
        _approveFlow = (cfg as List).isNotEmpty && cfg.first['value'] == 'true';
      } catch (_) {}
      final branches = await c.from('branches').select('id, name').eq('org_id', orgId).eq('is_active', true).order('name');

      // Chart of accounts: postable leaves (level 3+, no child), expense accounts first choice.
      final res = await c.rpc('get_voucher_master', params: {'p_org_id': orgId});
      final coa = List<Map<String, dynamic>>.from(((res as Map)['coa'] as List?) ?? []);
      int lvl(dynamic v) => v is num ? v.toInt() : int.tryParse('$v') ?? 0;
      final leaves = coa.where((a) => !coa.any((b) => b['parent_id'] == a['id']) && lvl(a['level']) >= 3).toList();
      var exp = leaves.where((a) => '${a['account_type']}' == 'expense').toList();
      if (exp.isEmpty) exp = leaves;
      _accounts = [
        for (final a in exp)
          {
            'id': '${a['id']}',
            'name': '${a['name'] ?? ''}',
            'account_type': '${a['account_type'] ?? 'expense'}',
            'label': '${a['code'] != null ? '${a['code']} - ' : ''}${a['name'] ?? ''}',
          }
      ]..sort((x, y) => '${x['label']}'.toLowerCase().compareTo('${y['label']}'.toLowerCase()));

      // Pre-select the expense account used by the last run.
      try {
        final last = await c.from('incentive_runs').select('entry_id').eq('org_id', orgId).order('created_at', ascending: false).limit(1);
        if ((last as List).isNotEmpty) {
          final ln = await c.from('journal_lines').select('account_id').eq('entry_id', '${last.first['entry_id']}').gt('debit', 0).limit(1);
          if ((ln as List).isNotEmpty && _accounts.any((a) => a['id'] == '${ln.first['account_id']}')) _accountId = '${ln.first['account_id']}';
        }
      } catch (_) {}

      if (!mounted) return;
      setState(() {
        _branches = List<Map<String, dynamic>>.from(branches);
        _loading = false;
      });
      await _run();
    } catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
      _snack(friendlyError('Could not load', e));
    }
  }

  /// Which dealers are already posted for the chosen month (their JV is not voided).
  Future<void> _loadPosted() async {
    final c = Supabase.instance.client;
    _posted.clear();
    _pending.clear();
    _runJvs = [];
    try {
      final runs = await _all((a, b) => c.from('incentive_runs').select('customer_id, entry_id, amount').eq('org_id', _orgId!).eq('period', _period).order('id').range(a, b));
      final ids = runs.map((r) => '${r['entry_id']}').toSet().toList();
      final entries = <String, Map<String, dynamic>>{};
      for (final part in _chunk(ids, 100)) {
        final es = await c.from('journal_entries').select('id, entry_number, entry_date, is_voided, status').inFilter('id', part);
        for (final e in es as List) { entries['${e['id']}'] = Map<String, dynamic>.from(e as Map); }
      }
      final perJv = <String, Map<String, dynamic>>{};
      for (final r in runs) {
        final e = entries['${r['entry_id']}'];
        if (e == null) continue;
        final voided = e['is_voided'] == true;
        final j = perJv.putIfAbsent('${r['entry_id']}', () => {'number': '${e['entry_number']}', 'date': '${e['entry_date'] ?? ''}', 'total': 0.0, 'dealers': 0, 'voided': voided});
        j['total'] = (j['total'] as double) + _d(r['amount']);
        j['dealers'] = (j['dealers'] as int) + 1;
        if (!voided) {
          // With the approval flow on, a JV submitted by a non-admin stays a draft until an admin approves it.
          if ('${e['status']}' == 'posted') { _posted['${r['customer_id']}'] = '${e['entry_number']}'; }
          else { _pending['${r['customer_id']}'] = '${e['entry_number']}'; }
        }
      }
      _runJvs = perJv.values.toList();
    } catch (_) {/* needs SQL 535 */}
  }

  Future<void> _run() async {
    if (_orgId == null) return;
    setState(() => _running = true);
    final c = Supabase.instance.client;
    final from = _ymd(_month), to = _ymd(_monthEnd(_month));
    final agg = <String, _Dealer>{};
    final lines = <_Ln>[];
    try {
      Future<void> pull(String head, String items, bool isReturn) async {
        final invs = await _all((a, b) {
          var q = c.from(head).select('id, customer_id, voucher_date').eq('org_id', _orgId!).eq('is_voided', false).gte('voucher_date', from).lte('voucher_date', to);
          if (_branch != 'accum') q = q.eq('branch_id', _branch);
          return q.order('id').range(a, b);
        });
        final docCust = <String, String>{}, docDate = <String, String>{};
        for (final i in invs) {
          final cid = i['customer_id'] as String?;
          if (cid != null) { docCust['${i['id']}'] = cid; docDate['${i['id']}'] = '${i['voucher_date']}'; }
        }
        final cols = isReturn ? 'id, invoice_id, product_id, line_total' : 'id, invoice_id, product_id, line_total, incentive_excluded, is_foc';
        for (final part in _chunk(docCust.keys.toList(), 100)) {
          final its = await _all((a, b) => c.from(items).select(cols).inFilter('invoice_id', part).order('id').range(a, b));
          for (final it in its) {
            final cid = docCust['${it['invoice_id']}'];
            if (cid == null) continue;
            final amt = _d(it['line_total']);
            final date = docDate['${it['invoice_id']}']!;
            if (isReturn) {
              lines.add(_Ln(cid, '${it['product_id']}', -amt, date));
            } else if (it['incentive_excluded'] != true && it['is_foc'] != true) {
              lines.add(_Ln(cid, '${it['product_id']}', amt, date));
            }
          }
        }
      }

      await pull('sales_invoices', 'sales_invoice_items', false);
      await pull('sales_return_invoices', 'sales_return_invoice_items', true);

      // Same rules as the Dealer Incentive Report: each line goes to the most specific matching scheme.
      final sch = await c.from('incentive_schemes').select('*').eq('org_id', _orgId!).eq('is_active', true).order('created_at', ascending: false);
      final slabRows = await _all((a, b) => c.from('incentive_scheme_slabs').select('*').eq('org_id', _orgId!).order('id').range(a, b));
      final scopeRows = await _all((a, b) => c.from('incentive_scheme_scopes').select('*').eq('org_id', _orgId!).order('id').range(a, b));
      final slabsBy = <String, List<Map<String, dynamic>>>{}, scopesBy = <String, Map<String, Set<String>>>{};
      for (final r in slabRows) { (slabsBy['${r['scheme_id']}'] ??= []).add(r); }
      for (final r in scopeRows) { ((scopesBy['${r['scheme_id']}'] ??= {})['${r['scope_type']}'] ??= {}).add('${r['scope_key']}'); }
      for (final l in slabsBy.values) { l.sort((x, y) => _d(x['from_amount']).compareTo(_d(y['from_amount']))); }
      final schemes = List<Map<String, dynamic>>.from(sch as List);

      bool matches(Map<String, dynamic> sc, _Ln l) {
        final vf = sc['valid_from'] as String?, vt = sc['valid_to'] as String?;
        if (vf != null && vf.isNotEmpty && l.date.compareTo(vf) < 0) return false;
        if (vt != null && vt.isNotEmpty && l.date.compareTo(vt) > 0) return false;
        final scopes = scopesBy['${sc['id']}'] ?? const <String, Set<String>>{};
        final cu = _customers[l.cid];
        bool ok(String type, bool Function(Set<String>) test) { final k = scopes[type]; return k == null || k.isEmpty || test(k); }
        return ok('customer_group', (k) => k.contains('${cu?['group_name'] ?? ''}'.trim())) &&
            ok('route', (k) => ((cu?['route_ids'] as Set<String>?) ?? <String>{}).any(k.contains)) &&
            ok('customer', (k) => k.contains(l.cid)) &&
            ok('main_group', (k) => k.contains(_prodMainGroup[l.pid] ?? '')) &&
            ok('product', (k) => k.contains(l.pid));
      }
      int specificity(Map<String, dynamic> sc) => (scopesBy['${sc['id']}'] ?? const <String, Set<String>>{}).values.where((v) => v.isNotEmpty).length;

      _Dealer dealer(String cid) => agg.putIfAbsent(cid, () {
            final cu = _customers[cid];
            return _Dealer(cid, '${cu?['code'] ?? ''}', '${cu?['shop_name'] ?? '(customer)'}');
          });
      final base = <String, Map<String, double>>{};
      for (final l in lines) {
        Map<String, dynamic>? best;
        for (final sc in schemes) {
          if (!matches(sc, l)) continue;
          if (best == null || specificity(sc) > specificity(best)) best = sc;
        }
        dealer(l.cid).eligible += l.amt;
        if (best != null) { (base[l.cid] ??= {})['${best['id']}'] = ((base[l.cid]?['${best['id']}']) ?? 0) + l.amt; }
      }
      for (final e in base.entries) {
        final r = agg[e.key]!;
        for (final se in e.value.entries) {
          final sc = schemes.firstWhere((x) => '${x['id']}' == se.key);
          final total = se.value;
          if (total <= 0) continue;
          double pct = 0;
          if (sc['scheme_type'] == 'fixed') {
            pct = _d(sc['fixed_percent']);
          } else {
            for (final sl in slabsBy[se.key] ?? const <Map<String, dynamic>>[]) {
              final to = sl['to_amount'];
              if (total >= _d(sl['from_amount']) && (to == null || total <= _d(to))) pct = _d(sl['percent']);
            }
          }
          if (pct > 0) { r.incentive += total * pct / 100; r.schemes.add('${sc['name'] ?? ''} (${_pctFmt.format(pct)}%)'); }
        }
      }

      await _loadPosted();
      final list = agg.values.where((r) => r.cents > 0).toList()..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      if (!mounted) return;
      setState(() {
        _rows = list;
        _selected
          ..clear()
          ..addAll(list.where((r) => !_posted.containsKey(r.cid) && !_pending.containsKey(r.cid)).map((r) => r.cid));
        _running = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _running = false);
      _snack(friendlyError('Could not work out the incentives', e));
    }
  }

  List<_Dealer> get _visible {
    final q = _search.text.trim().toLowerCase();
    return q.isEmpty ? _rows : _rows.where((r) => '${r.code} ${r.name}'.toLowerCase().contains(q)).toList();
  }

  double _sum(Iterable<_Dealer> l) => l.fold(0.0, (s, r) => s + r.cents / 100);
  Iterable<_Dealer> get _chosen => _rows.where((r) => _selected.contains(r.cid) && !_posted.containsKey(r.cid) && !_pending.containsKey(r.cid));

  String _narration(_Dealer r) => 'Dealer incentive for $_monthLabel: ${_pctFmt.format(double.parse(r.pct.toStringAsFixed(2)))}% on ${_money.format(r.eligible)} eligible sales';

  Future<void> _post() async {
    final u = ref.read(currentUserProvider);
    final orgId = _orgId;
    if (u == null || orgId == null || _saving) return;
    if (_accountId == null) { _snack('Choose the expense account first'); return; }
    final acct = _accounts.firstWhere((a) => a['id'] == _accountId);
    // Look again: another user may have posted some of these dealers a moment ago.
    await _loadPosted();
    final chosen = _chosen.toList();
    if (chosen.isEmpty) { setState(() {}); _snack('Nothing to post: every ticked dealer is already posted'); return; }
    final cents = chosen.fold<int>(0, (s, r) => s + r.cents);
    final total = cents / 100;

    final needsApproval = _approveFlow && !_isAdmin;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(needsApproval ? 'Submit incentives for approval?' : 'Post incentives?'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('${chosen.length} dealer${chosen.length == 1 ? '' : 's'} for $_monthLabel, total Rs. ${_money.format(total)}.'),
          const SizedBox(height: 8),
          Text('One journal voucher dated ${_dmy.format(_date)}${needsApproval ? ', saved as a draft until an admin approves it' : ''}:'),
          Text('  Debit: ${acct['label']}', style: const TextStyle(fontSize: 12.5)),
          const Text('  Credit: each dealer\u2019s account (reduces what they owe)', style: TextStyle(fontSize: 12.5)),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(needsApproval ? 'Submit' : 'Post')),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    setState(() => _saving = true);
    SavingOverlay.show(context, label: needsApproval ? 'Submitting…' : 'Posting incentives…');
    String? eId, eNum;
    try {
      final client = Supabase.instance.client;
      final yr = _date.year.toString();
      final ex = await client.from('journal_entries').select('entry_number').eq('org_id', orgId).eq('reference_type', 'jv').like('entry_number', '${await VoucherPrefix.of(orgId)}JV-$yr-%');
      var mx = 0;
      for (final r in (ex as List)) {
        final n = int.tryParse('${r['entry_number'] ?? ''}'.split('-').last) ?? 0;
        if (n > mx) mx = n;
      }
      eNum = '${await VoucherPrefix.of(orgId)}JV-$yr-${(mx + 1).toString().padLeft(4, '0')}';
      eId = 'jv_${DateTime.now().millisecondsSinceEpoch}';
      final bid = _branch != 'accum' ? _branch : (ref.read(selectedBranchProvider)?['id'] as String? ?? '');
      final arId = 'coa_${orgId}_1210'; // Accounts Receivable control account
      final entry = <String, dynamic>{
        'id': eId, 'org_id': orgId, 'branch_id': bid,
        'entry_number': eNum, 'entry_date': _ymd(_date),
        'description': 'Dealer incentive for $_monthLabel (${chosen.length} dealer${chosen.length == 1 ? '' : 's'})',
        'reference_type': 'jv', 'reference_id': eId, 'reference_number': eNum,
        'status': needsApproval ? 'draft' : 'posted', 'is_system_generated': false, 'created_by': u.id,
        // Same stamps as the Journal Voucher screen when the org-wide approval flow is on.
        if (_approveFlow) ...{
          'approval_status': needsApproval ? 'pending' : 'approved',
          if (!needsApproval) ...{'approved_by': u.id, 'approved_by_name': u.name, 'approved_at': DateTime.now().toUtc().toIso8601String()},
        },
      };
      final jl = <Map<String, dynamic>>[
        {
          'account_id': acct['id'], 'account_type': acct['account_type'], 'account_name': acct['name'], 'party_id': null,
          'debit': total, 'credit': 0,
          'description': 'Dealer incentive for $_monthLabel', 'line_order': 1,
        },
        for (var i = 0; i < chosen.length; i++)
          {
            'account_id': arId, 'account_type': 'customer', 'account_name': chosen[i].name, 'party_id': chosen[i].cid,
            'debit': 0, 'credit': chosen[i].cents / 100,
            'description': _narration(chosen[i]), 'line_order': i + 2,
          },
      ];
      await client.rpc('save_journal_entry', params: {'p_entry': entry, 'p_lines': jl});
    } catch (e) {
      SavingOverlay.hide();
      if (mounted) setState(() => _saving = false);
      _snack('Not posted: $e');
      return;
    }

    // The JV is in. Record which dealers it covers; if that fails, take the JV back out.
    try {
      await Supabase.instance.client.from('incentive_runs').insert([
        for (final r in chosen)
          {
            'org_id': orgId, 'period': _period, 'customer_id': r.cid, 'entry_id': eId,
            'eligible': r.eligible, 'percent': double.parse(r.pct.toStringAsFixed(4)), 'amount': r.cents / 100,
            'schemes': r.schemes.join(', '), 'created_by': u.id,
          }
      ]);
    } catch (e) {
      var undone = false;
      try {
        if (needsApproval) {
          // still a draft: just remove it
          await Supabase.instance.client.from('journal_lines').delete().eq('entry_id', eId);
          await Supabase.instance.client.from('journal_entries').delete().eq('id', eId);
        } else {
          await Supabase.instance.client.rpc('void_journal_voucher', params: {
            'p_id': eId, 'p_reason': 'Incentive run could not be recorded; reversed automatically', 'p_user': u.id, 'p_user_name': u.name,
          });
        }
        undone = true;
      } catch (_) {}
      SavingOverlay.hide();
      if (mounted) setState(() => _saving = false);
      if (mounted) {
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Posted, but not recorded'),
            content: Text('$eNum was posted but the run could not be recorded ($e). '
                '${undone ? 'It was removed again automatically, so nothing is posted. Please try once more.' : 'Please void or delete $eNum in Journal Vouchers, then try again, or the dealers could be posted twice.'}'),
            actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
          ),
        );
      }
      await _loadPosted();
      if (mounted) setState(() {});
      return;
    }

    SavingOverlay.hide();
    await _loadPosted();
    if (!mounted) return;
    setState(() {
      _saving = false;
      _selected.removeAll(chosen.map((r) => r.cid));
    });
    _snack(needsApproval
        ? '$eNum submitted for admin approval: ${chosen.length} dealers, Rs. ${_money.format(total)}'
        : '$eNum posted: ${chosen.length} dealers, Rs. ${_money.format(total)}');
  }

  // ── UI ──────────────────────────────────────────────────────────────

  Widget _tile(String label, String value, {Color? color}) => Container(
        width: 190,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: const Color(0xFFE2E8F0))),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label, style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
          const SizedBox(height: 4),
          Text(value, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: color ?? AppTheme.textPrimary)),
        ]),
      );

  Widget _filters() {
    return Wrap(spacing: 12, runSpacing: 10, crossAxisAlignment: WrapCrossAlignment.end, children: [
      SizedBox(
        width: 170,
        child: DropdownButtonFormField<DateTime>(
          value: _month,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Month', isDense: true, border: OutlineInputBorder()),
          items: [for (final m in _months) DropdownMenuItem(value: m, child: Text(DateFormat('MMMM yyyy').format(m)))],
          onChanged: _running || _saving ? null : (m) {
            if (m == null) return;
            setState(() { _month = m; _date = _monthEnd(m); });
            _run();
          },
        ),
      ),
      SizedBox(
        width: 190,
        child: DropdownButtonFormField<String>(
          value: _branch,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Branch', isDense: true, border: OutlineInputBorder()),
          items: [
            const DropdownMenuItem(value: 'accum', child: Text('All branches')),
            for (final b in _branches) DropdownMenuItem(value: '${b['id']}', child: Text('${b['name']}')),
          ],
          onChanged: _running || _saving ? null : (v) {
            if (v == null) return;
            setState(() => _branch = v);
            _run();
          },
        ),
      ),
      SizedBox(
        width: 300,
        child: DropdownButtonFormField<String>(
          value: _accounts.any((a) => a['id'] == _accountId) ? _accountId : null,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Expense account (debit)', isDense: true, border: OutlineInputBorder()),
          items: [for (final a in _accounts) DropdownMenuItem(value: '${a['id']}', child: Text('${a['label']}', overflow: TextOverflow.ellipsis))],
          onChanged: _saving ? null : (v) => setState(() => _accountId = v),
        ),
      ),
      SizedBox(
        width: 170,
        child: InkWell(
          onTap: _saving ? null : () async {
            final d = await showDatePicker(context: context, initialDate: _date, firstDate: DateTime(2020), lastDate: DateTime(2100));
            if (d != null) setState(() => _date = d);
          },
          child: InputDecorator(
            decoration: const InputDecoration(labelText: 'Posting date', isDense: true, border: OutlineInputBorder(), suffixIcon: Icon(Icons.calendar_today_outlined, size: 16)),
            child: Text(_dmy.format(_date)),
          ),
        ),
      ),
      SizedBox(
        width: 220,
        child: TextField(
          controller: _search,
          decoration: const InputDecoration(hintText: 'Search dealer', prefixIcon: Icon(Icons.search, size: 18), isDense: true, border: OutlineInputBorder()),
        ),
      ),
    ]);
  }

  Widget _cell(String t, int flex, {bool right = false, bool bold = false, Color? color, TextOverflow? overflow}) => Expanded(
        flex: flex,
        child: Text(t, textAlign: right ? TextAlign.right : TextAlign.left, overflow: overflow ?? TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12.5, fontWeight: bold ? FontWeight.w700 : FontWeight.w500, color: color)),
      );

  Widget _table() {
    final rows = _visible;
    final selectable = rows.where((r) => !_posted.containsKey(r.cid) && !_pending.containsKey(r.cid)).toList();
    final allOn = selectable.isNotEmpty && selectable.every((r) => _selected.contains(r.cid));
    const w = 880.0;
    return LayoutBuilder(builder: (context, bc) {
      final width = bc.maxWidth < w ? w : bc.maxWidth;
      return SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: SizedBox(
          width: width,
          child: Column(children: [
            Container(
              color: const Color(0xFFF1F5F9),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: Row(children: [
                SizedBox(width: 40, child: Checkbox(value: allOn, onChanged: _saving ? null : (v) => setState(() {
                  for (final r in selectable) { if (v == true) { _selected.add(r.cid); } else { _selected.remove(r.cid); } }
                }))),
                _cell('Dealer', 5, bold: true),
                _cell('Eligible sales', 2, right: true, bold: true),
                _cell('Scheme', 4, bold: true),
                _cell('%', 1, right: true, bold: true),
                _cell('Incentive', 2, right: true, bold: true),
                _cell('Status', 3, bold: true),
              ]),
            ),
            Expanded(
              child: rows.isEmpty
                  ? Center(child: Text(_running ? 'Working it out…' : 'No dealer has an incentive for this month.', style: const TextStyle(color: AppTheme.textSecondary)))
                  : ListView.separated(
                      itemCount: rows.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (_, i) {
                        final r = rows[i];
                        final pendJv = _pending[r.cid];
                        final jv = _posted[r.cid] ?? pendJv;
                        final done = jv != null;
                        final grey = done ? AppTheme.textSecondary : null;
                        return Container(
                          color: done ? const Color(0xFFF8FAFC) : null,
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                          child: Row(children: [
                            SizedBox(width: 40, child: Checkbox(
                              value: done ? false : _selected.contains(r.cid),
                              onChanged: done || _saving ? null : (v) => setState(() { if (v == true) { _selected.add(r.cid); } else { _selected.remove(r.cid); } }),
                            )),
                            _cell('${r.code.isEmpty ? '' : '${r.code}  '}${r.name}', 5, color: grey),
                            _cell(_money.format(r.eligible), 2, right: true, color: grey),
                            _cell(r.schemes.join(', '), 4, color: grey),
                            _cell(_pctFmt.format(double.parse(r.pct.toStringAsFixed(2))), 1, right: true, color: grey),
                            _cell(_money.format(r.cents / 100), 2, right: true, bold: true, color: grey),
                            Expanded(
                              flex: 3,
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                  decoration: BoxDecoration(color: pendJv != null ? const Color(0xFFDBEAFE) : done ? const Color(0xFFDCFCE7) : const Color(0xFFFEF3C7), borderRadius: BorderRadius.circular(10)),
                                  child: Text(pendJv != null ? 'Awaiting approval $jv' : done ? 'Posted $jv' : 'Not posted',
                                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: pendJv != null ? const Color(0xFF1E40AF) : done ? const Color(0xFF166534) : const Color(0xFF92400E))),
                                ),
                              ),
                            ),
                          ]),
                        );
                      },
                    ),
            ),
          ]),
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final postedRows = _rows.where((r) => _posted.containsKey(r.cid));
    final waiting = _rows.where((r) => !_posted.containsKey(r.cid) && !_pending.containsKey(r.cid));
    final chosen = _chosen.toList();
    final chosenTotal = _sum(chosen);
    return Container(
      color: AppTheme.background,
      padding: const EdgeInsets.all(24),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Post Incentives', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
        const SizedBox(height: 4),
        const Text('Month-end dealer incentive. One journal voucher for the run: a line per dealer, credited to their account.',
            style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
        const SizedBox(height: 12),
        if (_loading)
          const Expanded(child: Center(child: CircularProgressIndicator()))
        else ...[
          _filters(),
          const SizedBox(height: 12),
          Wrap(spacing: 10, runSpacing: 10, children: [
            _tile('Dealers with incentive', '${_rows.length}'),
            _tile('Total incentive', _money.format(_sum(_rows))),
            _tile('Already posted', '${_money.format(_sum(postedRows))}  (${postedRows.length})', color: const Color(0xFF166534)),
            _tile('Waiting', '${_money.format(_sum(waiting))}  (${waiting.length})', color: const Color(0xFF92400E)),
          ]),
          const SizedBox(height: 12),
          Expanded(child: Container(
            decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: const Color(0xFFE2E8F0))),
            child: _table(),
          )),
          const SizedBox(height: 10),
          if (_runJvs.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                'Posted for $_monthLabel: ${_runJvs.map((j) => '${j['number']} (${j['dealers']} dealers, ${_money.format(j['total'])}${j['voided'] == true ? ', voided' : ''})').join('   |   ')}',
                style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary),
              ),
            ),
          Row(children: [
            Expanded(
              child: Text('To undo a run, void its journal voucher in Journal Vouchers. Its dealers then show as Not posted again.${_approveFlow ? ' Approval flow is on: only an admin can post, others submit for approval.' : ''}',
                  style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
            ),
            const SizedBox(width: 12),
            FilledButton.icon(
              onPressed: chosen.isEmpty || _saving || _running ? null : _post,
              icon: const Icon(Icons.send_outlined, size: 16),
              label: Text('${_approveFlow && !_isAdmin ? 'Submit for approval' : 'Post selected'} (${chosen.length})${chosen.isEmpty ? '' : '  ·  ${_money.format(chosenTotal)}'}'),
            ),
          ]),
        ],
      ]),
    );
  }
}
