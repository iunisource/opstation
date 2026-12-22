import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';
import '../../auth/auth_controller.dart';

/// Balance Alert Overrides: every time someone pressed "Proceed anyway" at the
/// credit-limit / overdue-aging alert while creating a Delivery Order (SQL 540).
/// Filter by user, date, alert type and status; tick events as cleared.
class ErpBalanceAlertOverridesScreen extends ConsumerStatefulWidget {
  const ErpBalanceAlertOverridesScreen({super.key});
  @override
  ConsumerState<ErpBalanceAlertOverridesScreen> createState() => _ErpBalanceAlertOverridesScreenState();
}

class _ErpBalanceAlertOverridesScreenState extends ConsumerState<ErpBalanceAlertOverridesScreen> {
  List<Map<String, dynamic>> _rows = [];
  // customer_id -> {issue_type: current standing text}
  final Map<String, Map<String, String>> _now = {};
  bool _loading = true;
  String? _error;
  DateTime _from = DateTime.now().subtract(const Duration(days: 30));
  DateTime _to = DateTime.now();
  String _user = ''; // '' = all (matches overridden_by_name)
  String _type = ''; // '' | credit_limit | aging
  String _status = ''; // '' | waiting | cleared
  String _search = '';
  bool _grouped = false;
  final Set<String> _picked = {};
  bool _busy = false;

  String? get _orgId => ref.read(currentUserProvider)?.orgId;
  final _money = NumberFormat('#,##0');

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final orgId = _orgId;
    if (orgId == null) return;
    setState(() { _loading = true; _error = null; });
    try {
      final client = Supabase.instance.client;
      final from = DateTime(_from.year, _from.month, _from.day);
      final to = DateTime(_to.year, _to.month, _to.day).add(const Duration(days: 1));
      final res = await client.from('balance_alert_overrides')
          .select()
          .eq('org_id', orgId)
          .gte('overridden_at', from.toUtc().toIso8601String())
          .lt('overridden_at', to.toUtc().toIso8601String())
          .order('overridden_at', ascending: false)
          .limit(3000);
      final rows = List<Map<String, dynamic>>.from(res as List);
      _picked.clear();
      if (!mounted) return;
      setState(() { _rows = rows; _loading = false; });
      await _loadNow(orgId, rows);
    } catch (e) {
      if (!mounted) return;
      setState(() { _loading = false; _error = friendlyError('Could not load the report', e); });
    }
  }

  /// Current standing per customer for rows still waiting to clear: one batch
  /// of aging + credit-limit lookups, not one per row.
  Future<void> _loadNow(String orgId, List<Map<String, dynamic>> rows) async {
    final waiting = rows.where((r) => r['cleared'] != true && r['customer_id'] != null).toList();
    if (waiting.isEmpty) return;
    final ids = waiting.map((r) => r['customer_id'] as String).toSet().toList();
    try {
      final client = Supabase.instance.client;
      final params = {'p_org_id': orgId, 'p_as_of': DateFormat('yyyy-MM-dd').format(DateTime.now())};
      final agg = await client.rpc('rpc_customer_aging', params: params) as List;
      final det = await client.rpc('rpc_customer_aging_detail', params: params) as List;
      final cust = await client.from('customers').select('id, credit_limit').inFilter('id', ids);
      final limitBy = {for (final c in cust as List) c['id'] as String: (c['credit_limit'] as num?)?.toDouble() ?? 0};
      final balBy = <String, double>{};
      for (final a in agg) {
        final m = a as Map;
        balBy[m['customer_id'] as String] = (m['total'] as num?)?.toDouble() ?? 0;
      }
      final next = <String, Map<String, String>>{};
      for (final r in waiting) {
        final cid = r['customer_id'] as String;
        final out = next.putIfAbsent(cid, () => {});
        if (r['issue_type'] == 'credit_limit') {
          final limit = limitBy[cid] ?? 0;
          final bal = balBy[cid] ?? 0;
          out['credit_limit'] = (limit > 0 && bal > limit) ? 'Still over' : 'Within limit';
        } else {
          final days = (r['aged_days'] as num?)?.toInt() ?? 0;
          var aged = false;
          for (final d in det) {
            final m = d as Map;
            if (m['customer_id'] != cid) continue;
            final age = (m['age_days'] as num?)?.toInt() ?? 0;
            final amt = (m['open_amt'] as num?)?.toDouble() ?? 0;
            if (days > 0 && age >= days && amt > 0) { aged = true; break; }
          }
          out['aging'] = aged ? 'Still aged' : 'No longer aged';
        }
      }
      if (!mounted) return;
      setState(() { _now..clear()..addAll(next); });
    } catch (_) {
      // "Now" is a convenience; the report works without it.
    }
  }

  List<Map<String, dynamic>> get _visible {
    final q = _search.trim().toLowerCase();
    final v = _rows.where((r) {
      if (_user.isNotEmpty && (r['overridden_by_name'] ?? '') != _user) return false;
      if (_type.isNotEmpty && r['issue_type'] != _type) return false;
      if (_status == 'waiting' && r['cleared'] == true) return false;
      if (_status == 'cleared' && r['cleared'] != true) return false;
      if (q.isNotEmpty) {
        final hay = '${r['customer_name'] ?? ''} ${r['do_number'] ?? ''}'.toLowerCase();
        if (!hay.contains(q)) return false;
      }
      return true;
    }).toList();
    if (_grouped) {
      v.sort((a, b) {
        final c = '${a['overridden_by_name'] ?? ''}'.compareTo('${b['overridden_by_name'] ?? ''}');
        return c != 0 ? c : '${b['overridden_at']}'.compareTo('${a['overridden_at']}');
      });
    }
    return v;
  }

  List<String> get _users {
    final s = _rows.map((r) => (r['overridden_by_name'] as String?) ?? '').where((n) => n.isNotEmpty).toSet().toList()..sort();
    return s;
  }

  Future<void> _setCleared(bool cleared) async {
    final orgId = _orgId;
    if (orgId == null || _picked.isEmpty || _busy) return;
    final ids = _rows
        .where((r) => _picked.contains(r['id']) && (r['cleared'] == true) != cleared)
        .map((r) => r['id'] as String)
        .toList();
    if (ids.isEmpty) return;
    setState(() => _busy = true);
    try {
      await Supabase.instance.client.rpc('clear_balance_alert_overrides', params: {
        'p_org_id': orgId,
        'p_ids': ids,
        'p_cleared': cleared,
        'p_user_name': ref.read(currentUserProvider)?.name,
      });
      await _load();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('That did not save', e))));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickDate(bool from) async {
    final d = await showDatePicker(
      context: context,
      initialDate: from ? _from : _to,
      firstDate: DateTime(2024),
      lastDate: DateTime.now().add(const Duration(days: 1)),
    );
    if (d == null) return;
    setState(() { if (from) { _from = d; } else { _to = d; } });
    _load();
  }

  String _detailText(Map<String, dynamic> r) {
    if (r['issue_type'] == 'credit_limit') {
      final over = (r['over_by'] as num?)?.toDouble() ?? 0;
      return 'Over by ${_money.format(over)}';
    }
    final n = (r['aged_invoice_count'] as num?)?.toInt() ?? 0;
    final amt = (r['aged_amount'] as num?)?.toDouble() ?? 0;
    final d = (r['aged_days'] as num?)?.toInt() ?? 0;
    return '$n inv, ${_money.format(amt)} aged $d+';
  }

  Widget _pill(String text, Color c) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(color: c.withOpacity(0.12), borderRadius: BorderRadius.circular(10)),
        child: Text(text, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: c)),
      );

  Widget _tile(String label, int n) => Expanded(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('$n', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
            Text(label, style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
          ]),
        ),
      );

  Widget _box(Widget child) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
        child: child,
      );

  Widget _dd(String value, List<MapEntry<String, String>> items, ValueChanged<String> onChanged) =>
      _box(DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: items.any((e) => e.key == value) ? value : '',
          isDense: true,
          items: [for (final e in items) DropdownMenuItem(value: e.key, child: Text(e.value, style: const TextStyle(fontSize: 13)))],
          onChanged: (v) => setState(() => onChanged(v ?? '')),
        ),
      ));

  Widget _row(Map<String, dynamic> r, bool narrow) {
    final id = r['id'] as String;
    final cleared = r['cleared'] == true;
    final at = DateTime.tryParse('${r['overridden_at']}')?.toLocal();
    final when = at == null ? '' : DateFormat('d MMM, h:mm a').format(at);
    final isAging = r['issue_type'] == 'aging';
    final note = ((r['reason_note'] as String?) ?? '').trim();
    final grey = cleared ? AppTheme.textSecondary : AppTheme.textPrimary;
    final cid = r['customer_id'] as String?;
    final nowText = cleared ? null : (cid == null ? null : _now[cid]?[r['issue_type'] as String]);
    final clearedAt = DateTime.tryParse('${r['cleared_at']}')?.toLocal();

    final doLink = InkWell(
      onTap: (r['delivery_order_id'] == null) ? null : () => context.go('/erp/delivery-orders?focus=${r['delivery_order_id']}'),
      child: Text('${r['do_number'] ?? '-'}',
          style: TextStyle(fontSize: 12.5, color: r['delivery_order_id'] == null ? grey : AppTheme.primary, fontWeight: FontWeight.w600)),
    );
    final customerBlock = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('${r['customer_name'] ?? '-'}', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: grey)),
      const SizedBox(height: 3),
      Wrap(spacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
        _pill(isAging ? 'Aging' : 'Credit limit', isAging ? AppTheme.warning : AppTheme.danger),
        Text(_detailText(r), style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
      ]),
    ]);
    final reasonBlock = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('${r['reason_code'] ?? ''}', style: TextStyle(fontSize: 12.5, color: grey)),
      if (note.isNotEmpty) Text(note, style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
    ]);
    final nowBlock = cleared
        ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            _pill('Cleared', AppTheme.success),
            Text('by ${r['cleared_by_name'] ?? '-'}${clearedAt == null ? '' : ', ${DateFormat('d MMM').format(clearedAt)}'}',
                style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
          ])
        : Text(nowText ?? '-',
            style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: (nowText == 'Still over' || nowText == 'Still aged') ? AppTheme.danger : AppTheme.textSecondary));

    final check = Checkbox(
      value: _picked.contains(id),
      onChanged: (v) => setState(() { if (v == true) { _picked.add(id); } else { _picked.remove(id); } }),
    );

    if (narrow) {
      return Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          check,
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [doLink, const SizedBox(width: 8), Text(when, style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary))]),
              const SizedBox(height: 4),
              customerBlock,
              const SizedBox(height: 4),
              Text('By ${r['overridden_by_name'] ?? '-'}', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
              reasonBlock,
              const SizedBox(height: 4),
              nowBlock,
            ]),
          ),
        ]),
      );
    }
    return Container(
      decoration: BoxDecoration(
        color: cleared ? const Color(0xFFF8FAFC) : Colors.white,
        border: const Border(bottom: BorderSide(color: AppTheme.border)),
      ),
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SizedBox(width: 40, child: check),
        SizedBox(width: 110, child: Padding(padding: const EdgeInsets.only(top: 12), child: Text(when, style: TextStyle(fontSize: 12, color: grey)))),
        SizedBox(width: 120, child: Padding(padding: const EdgeInsets.only(top: 12), child: doLink)),
        Expanded(flex: 4, child: Padding(padding: const EdgeInsets.only(top: 8), child: customerBlock)),
        SizedBox(width: 110, child: Padding(padding: const EdgeInsets.only(top: 12), child: Text('${r['overridden_by_name'] ?? '-'}', style: TextStyle(fontSize: 12.5, color: grey)))),
        Expanded(flex: 3, child: Padding(padding: const EdgeInsets.only(top: 8), child: reasonBlock)),
        SizedBox(width: 130, child: Padding(padding: const EdgeInsets.only(top: 8), child: nowBlock)),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final v = _visible;
    final waiting = v.where((r) => r['cleared'] != true).length;
    final clearedN = v.length - waiting;
    final stillOver = v.where((r) {
      if (r['cleared'] == true) return false;
      final cid = r['customer_id'] as String?;
      final t = cid == null ? null : _now[cid]?[r['issue_type'] as String];
      return t == 'Still over' || t == 'Still aged';
    }).length;
    final narrow = MediaQuery.of(context).size.width < 820;
    final df = DateFormat('d MMM yyyy');
    final pickable = v.where((r) => r['cleared'] != true).map((r) => r['id'] as String).toList();
    final allTicked = pickable.isNotEmpty && pickable.every(_picked.contains);
    final pickedCleared = v.any((r) => _picked.contains(r['id']) && r['cleared'] == true);

    final body = <Widget>[];
    String lastUser = '\u0000';
    for (final r in v) {
      if (_grouped) {
        final u = (r['overridden_by_name'] as String?) ?? '-';
        if (u != lastUser) {
          lastUser = u;
          final mine = v.where((x) => ((x['overridden_by_name'] as String?) ?? '-') == u).toList();
          final w = mine.where((x) => x['cleared'] != true).length;
          body.add(Container(
            width: double.infinity,
            margin: const EdgeInsets.only(top: 8),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            color: const Color(0xFFEFF3F8),
            child: Text('$u   ${mine.length} overrides, $w waiting',
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
          ));
        }
      }
      body.add(_row(r, narrow));
    }

    return Container(
      color: AppTheme.background,
      child: Column(children: [
        Container(
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 12),
          decoration: const BoxDecoration(color: Colors.white, border: Border(bottom: BorderSide(color: AppTheme.border))),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: const [
              Icon(Icons.shield_outlined, color: AppTheme.primary),
              SizedBox(width: 10),
              Text('Balance Alert Overrides', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            ]),
            const SizedBox(height: 4),
            const Text('Delivery Orders created over a credit limit or overdue aging alert, with who overrode it and why.',
                style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
            const SizedBox(height: 12),
            Wrap(spacing: 10, runSpacing: 10, crossAxisAlignment: WrapCrossAlignment.center, children: [
              OutlinedButton(onPressed: () => _pickDate(true), child: Text('From ${df.format(_from)}')),
              OutlinedButton(onPressed: () => _pickDate(false), child: Text('To ${df.format(_to)}')),
              _dd(_user, [const MapEntry('', 'All users'), for (final u in _users) MapEntry(u, u)], (x) => _user = x),
              _dd(_type, const [MapEntry('', 'All alert types'), MapEntry('credit_limit', 'Credit limit'), MapEntry('aging', 'Aging')], (x) => _type = x),
              _dd(_status, const [MapEntry('', 'All statuses'), MapEntry('waiting', 'Waiting to clear'), MapEntry('cleared', 'Cleared')], (x) => _status = x),
              SizedBox(
                width: 200,
                child: TextField(
                  decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), hintText: 'Customer or DO', prefixIcon: Icon(Icons.search, size: 18)),
                  onChanged: (t) => setState(() => _search = t),
                ),
              ),
              FilterChip(label: const Text('Group by user'), selected: _grouped, onSelected: (x) => setState(() => _grouped = x)),
              IconButton(tooltip: 'Refresh', icon: const Icon(Icons.refresh), onPressed: _loading ? null : _load),
            ]),
          ]),
        ),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _error != null
                  ? Center(child: Text(_error!, style: const TextStyle(color: AppTheme.danger)))
                  : ListView(padding: const EdgeInsets.all(16), children: [
                      Row(children: [
                        _tile('Overrides', v.length),
                        const SizedBox(width: 8),
                        _tile('Waiting to clear', waiting),
                        const SizedBox(width: 8),
                        _tile('Cleared', clearedN),
                        const SizedBox(width: 8),
                        _tile('Still a problem', stillOver),
                      ]),
                      const SizedBox(height: 12),
                      if (v.isEmpty)
                        const Padding(
                          padding: EdgeInsets.all(24),
                          child: Center(child: Text('No overrides for these filters.', style: TextStyle(color: AppTheme.textSecondary))),
                        )
                      else ...[
                        if (!narrow)
                          Container(
                            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                            decoration: const BoxDecoration(color: Colors.white, border: Border(bottom: BorderSide(color: AppTheme.border))),
                            child: Row(children: [
                              SizedBox(
                                width: 40,
                                child: Checkbox(
                                  value: allTicked,
                                  onChanged: pickable.isEmpty
                                      ? null
                                      : (x) => setState(() { if (x == true) { _picked.addAll(pickable); } else { _picked.removeAll(pickable); } }),
                                ),
                              ),
                              const SizedBox(width: 110, child: Text('When', style: _th)),
                              const SizedBox(width: 120, child: Text('DO', style: _th)),
                              const Expanded(flex: 4, child: Text('Customer and alert', style: _th)),
                              const SizedBox(width: 110, child: Text('By', style: _th)),
                              const Expanded(flex: 3, child: Text('Reason', style: _th)),
                              const SizedBox(width: 130, child: Text('Now', style: _th)),
                            ]),
                          ),
                        ...body,
                        const SizedBox(height: 12),
                        Row(children: [
                          Text('${_picked.length} selected', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                          const Spacer(),
                          if (pickedCleared)
                            TextButton(onPressed: _busy ? null : () => _setCleared(false), child: const Text('Mark as not cleared')),
                          ElevatedButton(
                            onPressed: (_busy || _picked.isEmpty) ? null : () => _setCleared(true),
                            child: Text(_busy ? 'Saving…' : 'Mark selected as cleared'),
                          ),
                        ]),
                      ],
                    ]),
        ),
      ]),
    );
  }
}

const _th = TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: AppTheme.textSecondary);
