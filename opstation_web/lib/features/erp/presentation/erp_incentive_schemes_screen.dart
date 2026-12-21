import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/search/text_search.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';
import '../../auth/auth_controller.dart';

/// Dealer incentive programs: Fixed % or Slab on a dealer's eligible net sales. Offer-based rewards stay in
/// Schemes & Offers. Needs SQL 533.
class ErpIncentiveSchemesScreen extends ConsumerStatefulWidget {
  const ErpIncentiveSchemesScreen({super.key});
  @override
  ConsumerState<ErpIncentiveSchemesScreen> createState() => _State();
}

class _State extends ConsumerState<ErpIncentiveSchemesScreen> {
  bool _loading = true;
  String? _orgId;
  List<Map<String, dynamic>> _schemes = [];
  Map<String, List<Map<String, dynamic>>> _slabs = {}, _scopes = {};
  // pick lists: key -> label
  Map<String, String> _groups = {}, _routes = {}, _customers = {}, _mainGroups = {};
  final _dmy = DateFormat('dd/MM/yyyy');

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _snack(String m) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  Future<List<Map<String, dynamic>>> _all(Future Function(int a, int b) page) async {
    final out = <Map<String, dynamic>>[];
    for (var from = 0; from < 1000000; from += 1000) {
      final r = await page(from, from + 999) as List;
      for (final e in r) { out.add(Map<String, dynamic>.from(e as Map)); }
      if (r.length < 1000) break;
    }
    return out;
  }

  Future<void> _load() async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) { setState(() => _loading = false); return; }
    _orgId = orgId;
    try {
      final c = Supabase.instance.client;
      final sch = await c.from('incentive_schemes').select('*').eq('org_id', orgId).order('created_at', ascending: false);
      final slabs = await c.from('incentive_scheme_slabs').select('*').eq('org_id', orgId).order('from_amount');
      final scopes = await c.from('incentive_scheme_scopes').select('*').eq('org_id', orgId);
      final custs = await _all((a, b) => c.from('customers').select('id, shop_name, code, group_name').eq('org_id', orgId).order('id').range(a, b));
      final routes = await c.from('sales_routes').select('id, name').eq('org_id', orgId);
      final prods = await _all((a, b) => c.from('products').select('id, product_main_group').eq('org_id', orgId).order('id').range(a, b));
      final sm = <String, List<Map<String, dynamic>>>{}, sc = <String, List<Map<String, dynamic>>>{};
      for (final r in slabs as List) { (sm['${r['scheme_id']}'] ??= []).add(Map<String, dynamic>.from(r as Map)); }
      for (final r in scopes as List) { (sc['${r['scheme_id']}'] ??= []).add(Map<String, dynamic>.from(r as Map)); }
      Map<String, String> distinct(Iterable<dynamic> v) {
        final s = v.map((e) => '${e ?? ''}'.trim()).where((e) => e.isNotEmpty).toSet().toList()..sort();
        return {for (final e in s) e: e};
      }
      if (!mounted) return;
      setState(() {
        _schemes = List<Map<String, dynamic>>.from(sch as List);
        _slabs = sm;
        _scopes = sc;
        _groups = distinct(custs.map((r) => r['group_name']));
        _mainGroups = distinct(prods.map((r) => r['product_main_group']));
        _routes = {for (final r in routes as List) '${r['id']}': '${r['name'] ?? ''}'};
        _customers = {for (final r in custs) '${r['id']}': '${r['shop_name'] ?? ''}${(r['code'] ?? '').toString().isEmpty ? '' : '  (${r['code']})'}'};
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
      _snack(friendlyError('Could not load incentive programs', e));
    }
  }

  String _scopeText(String id) {
    final rows = _scopes[id] ?? const [];
    if (rows.isEmpty) return 'All customers · All products';
    String part(String type, String label) {
      final n = rows.where((r) => r['scope_type'] == type).length;
      return n == 0 ? '' : '$n $label';
    }
    final parts = [part('customer_group', 'group(s)'), part('route', 'route(s)'), part('customer', 'customer(s)'), part('main_group', 'product group(s)')].where((e) => e.isNotEmpty);
    return parts.join(' · ');
  }

  String _rateText(Map<String, dynamic> s) {
    if (s['scheme_type'] == 'fixed') return 'Fixed ${_pct(s['fixed_percent'])}%';
    final sl = _slabs['${s['id']}'] ?? const [];
    return 'Slab: ${sl.map((e) => _pct(e['percent'])).join(' / ')}%';
  }

  String _pct(dynamic v) => ((v as num?) ?? 0).toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');

  Future<void> _edit([Map<String, dynamic>? scheme]) async {
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _SchemeDialog(
        orgId: _orgId!,
        userId: ref.read(currentUserProvider)?.id,
        scheme: scheme,
        slabs: scheme == null ? const [] : (_slabs['${scheme['id']}'] ?? const []),
        scopes: scheme == null ? const [] : (_scopes['${scheme['id']}'] ?? const []),
        groups: _groups, routes: _routes, customers: _customers, mainGroups: _mainGroups,
      ),
    );
    if (ok == true) { setState(() => _loading = true); _load(); }
  }

  Future<void> _toggle(Map<String, dynamic> s) async {
    try {
      await Supabase.instance.client.from('incentive_schemes').update({'is_active': !(s['is_active'] == true), 'updated_at': DateTime.now().toUtc().toIso8601String()}).eq('id', s['id']);
      _load();
    } catch (e) { _snack(friendlyError('Could not update', e)); }
  }

  Future<void> _delete(Map<String, dynamic> s) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete incentive program?'),
        content: Text('"${s['name']}" will be removed. Past reports will no longer use it.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger), onPressed: () => Navigator.pop(ctx, true), child: const Text('Delete')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await Supabase.instance.client.from('incentive_schemes').delete().eq('id', s['id']);
      _load();
    } catch (e) { _snack(friendlyError('Could not delete', e)); }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      color: AppTheme.background,
      padding: const EdgeInsets.all(24),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Text('Incentive Programs', style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
          const Spacer(),
          ElevatedButton.icon(onPressed: _loading ? null : () => _edit(), icon: const Icon(Icons.add, size: 18), label: const Text('New incentive program')),
        ]),
        const SizedBox(height: 4),
        const Text('Dealer incentive on eligible net sales. Lines that used a scheme marked "not counted" are left out. Offer-based rewards stay in Schemes & Offers.',
            style: TextStyle(color: AppTheme.textSecondary)),
        const SizedBox(height: 14),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _schemes.isEmpty
                  ? const Center(child: Text('No incentive programs yet.', style: TextStyle(color: AppTheme.textSecondary)))
                  : ListView.separated(
                      itemCount: _schemes.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (_, i) {
                        final s = _schemes[i];
                        final active = s['is_active'] == true;
                        final from = s['valid_from'] as String?, to = s['valid_to'] as String?;
                        final dates = (from == null && to == null) ? 'No date limit' : '${from == null ? '…' : _dmy.format(DateTime.parse(from))} – ${to == null ? '…' : _dmy.format(DateTime.parse(to))}';
                        return Container(
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
                          child: Row(children: [
                            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              Row(children: [
                                Flexible(child: Text('${s['name']}', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700))),
                                const SizedBox(width: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                  decoration: BoxDecoration(color: const Color(0xFFE6EEFF), borderRadius: BorderRadius.circular(6)),
                                  child: Text(_rateText(s), style: const TextStyle(fontSize: 11.5, color: Color(0xFF1E40AF), fontWeight: FontWeight.w600)),
                                ),
                              ]),
                              const SizedBox(height: 3),
                              Text('${_scopeText('${s['id']}')} · $dates', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                            ])),
                            Switch(value: active, onChanged: (_) => _toggle(s)),
                            IconButton(icon: const Icon(Icons.edit_outlined, size: 18), onPressed: () => _edit(s)),
                            IconButton(icon: const Icon(Icons.delete_outline, size: 18, color: AppTheme.danger), onPressed: () => _delete(s)),
                          ]),
                        );
                      },
                    ),
        ),
      ]),
    );
  }
}

class _SlabRow {
  final from = TextEditingController(), to = TextEditingController(), pct = TextEditingController();
  void dispose() { from.dispose(); to.dispose(); pct.dispose(); }
}

class _SchemeDialog extends StatefulWidget {
  final String orgId;
  final String? userId;
  final Map<String, dynamic>? scheme;
  final List<Map<String, dynamic>> slabs, scopes;
  final Map<String, String> groups, routes, customers, mainGroups;
  const _SchemeDialog({required this.orgId, this.userId, this.scheme, required this.slabs, required this.scopes, required this.groups, required this.routes, required this.customers, required this.mainGroups});
  @override
  State<_SchemeDialog> createState() => _SchemeDialogState();
}

class _SchemeDialogState extends State<_SchemeDialog> {
  final _name = TextEditingController(), _fixed = TextEditingController();
  String _type = 'fixed';
  bool _active = true, _saving = false;
  DateTime? _from, _to;
  final _rows = <_SlabRow>[];
  final Map<String, Set<String>> _scope = {'customer_group': {}, 'route': {}, 'customer': {}, 'main_group': {}};
  final _dmy = DateFormat('dd/MM/yyyy');

  @override
  void initState() {
    super.initState();
    final s = widget.scheme;
    if (s != null) {
      _name.text = '${s['name'] ?? ''}';
      _type = '${s['scheme_type'] ?? 'fixed'}';
      _fixed.text = s['fixed_percent'] == null ? '' : '${s['fixed_percent']}';
      _active = s['is_active'] != false;
      _from = s['valid_from'] == null ? null : DateTime.parse('${s['valid_from']}');
      _to = s['valid_to'] == null ? null : DateTime.parse('${s['valid_to']}');
      for (final r in widget.slabs) {
        final row = _SlabRow();
        row.from.text = '${r['from_amount'] ?? ''}';
        row.to.text = r['to_amount'] == null ? '' : '${r['to_amount']}';
        row.pct.text = '${r['percent'] ?? ''}';
        _rows.add(row);
      }
      for (final r in widget.scopes) { _scope[r['scope_type']]?.add('${r['scope_key']}'); }
    }
    if (_rows.isEmpty) { _rows.add(_SlabRow()); }
  }

  @override
  void dispose() {
    _name.dispose();
    _fixed.dispose();
    for (final r in _rows) { r.dispose(); }
    super.dispose();
  }

  void _snack(String m) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));

  Future<void> _pickDate(bool from) async {
    final d = await showDatePicker(context: context, initialDate: (from ? _from : _to) ?? DateTime.now(), firstDate: DateTime(2020), lastDate: DateTime(2100));
    if (d != null) setState(() => from ? _from = d : _to = d);
  }

  Future<void> _pickScope(String type, String title, Map<String, String> options) async {
    final work = Set<String>.from(_scope[type]!);
    final search = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setDlg) {
        final shown = options.entries.where((o) => matchesQuery(o.value, search.text)).toList();
        return AlertDialog(
          title: Text(title, style: const TextStyle(fontSize: 17)),
          content: SizedBox(width: 380, height: 420, child: Column(children: [
            TextField(controller: search, autofocus: true, decoration: const InputDecoration(hintText: 'Search…', prefixIcon: Icon(Icons.search, size: 18), isDense: true, border: OutlineInputBorder()), onChanged: (_) => setDlg(() {})),
            Row(children: [
              Text(work.isEmpty ? 'Nothing picked (all)' : '${work.length} selected', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
              const Spacer(),
              TextButton(onPressed: work.isEmpty ? null : () => setDlg(work.clear), child: const Text('Clear', style: TextStyle(fontSize: 12))),
            ]),
            const Divider(height: 1),
            Expanded(child: ListView.builder(
              itemCount: shown.length,
              itemBuilder: (_, i) => CheckboxListTile(
                dense: true,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(shown[i].value, style: const TextStyle(fontSize: 13), maxLines: 1, overflow: TextOverflow.ellipsis),
                value: work.contains(shown[i].key),
                onChanged: (v) => setDlg(() => v == true ? work.add(shown[i].key) : work.remove(shown[i].key)),
              ),
            )),
          ])),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            ElevatedButton(onPressed: () { setState(() => _scope[type] = work); Navigator.pop(ctx); }, child: const Text('Apply')),
          ],
        );
      }),
    );
    search.dispose();
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    if (name.isEmpty) { _snack('Give the scheme a name'); return; }
    double? fixed;
    final slabs = <Map<String, double?>>[];
    if (_type == 'fixed') {
      fixed = double.tryParse(_fixed.text.trim());
      if (fixed == null || fixed <= 0 || fixed > 100) { _snack('Enter a percentage between 0 and 100'); return; }
    } else {
      for (final r in _rows) {
        final f = double.tryParse(r.from.text.replaceAll(',', '').trim());
        final t = r.to.text.trim().isEmpty ? null : double.tryParse(r.to.text.replaceAll(',', '').trim());
        final p = double.tryParse(r.pct.text.trim());
        if (f == null && p == null && t == null) continue;
        if (f == null || p == null || p < 0 || p > 100) { _snack('Each slab needs a From amount and a percentage'); return; }
        if (t != null && t < f) { _snack('A slab "To" must be above its "From"'); return; }
        slabs.add({'from': f, 'to': t, 'pct': p});
      }
      if (slabs.isEmpty) { _snack('Add at least one slab'); return; }
    }
    if (_from != null && _to != null && _to!.isBefore(_from!)) { _snack('"To" date is before "From"'); return; }
    setState(() => _saving = true);
    final c = Supabase.instance.client;
    final isEdit = widget.scheme != null;
    final id = isEdit ? '${widget.scheme!['id']}' : 'incs_${DateTime.now().millisecondsSinceEpoch}';
    final ymd = DateFormat('yyyy-MM-dd');
    try {
      final header = {
        'id': id, 'org_id': widget.orgId, 'name': name, 'scheme_type': _type,
        'fixed_percent': _type == 'fixed' ? fixed : null,
        'valid_from': _from == null ? null : ymd.format(_from!),
        'valid_to': _to == null ? null : ymd.format(_to!),
        'is_active': _active,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
        if (!isEdit) 'created_by': widget.userId,
      };
      if (isEdit) { await c.from('incentive_schemes').update(header).eq('id', id); } else { await c.from('incentive_schemes').insert(header); }
      await c.from('incentive_scheme_slabs').delete().eq('scheme_id', id);
      await c.from('incentive_scheme_scopes').delete().eq('scheme_id', id);
      if (_type == 'slab') {
        await c.from('incentive_scheme_slabs').insert([
          for (var i = 0; i < slabs.length; i++)
            {'id': 'incslab_${DateTime.now().microsecondsSinceEpoch}_$i', 'org_id': widget.orgId, 'scheme_id': id,
             'from_amount': slabs[i]['from'], 'to_amount': slabs[i]['to'], 'percent': slabs[i]['pct']},
        ]);
      }
      final scopeRows = [
        for (final e in _scope.entries) for (final k in e.value) {'org_id': widget.orgId, 'scheme_id': id, 'scope_type': e.key, 'scope_key': k},
      ];
      if (scopeRows.isNotEmpty) await c.from('incentive_scheme_scopes').insert(scopeRows);
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) setState(() => _saving = false);
      _snack(friendlyError('Could not save', e));
    }
  }

  Widget _scopeRow(String label, String type, Map<String, String> options) {
    final n = _scope[type]!.length;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(children: [
        SizedBox(width: 130, child: Text(label, style: const TextStyle(fontSize: 13))),
        Expanded(child: InkWell(
          onTap: options.isEmpty ? null : () => _pickScope(type, label, options),
          child: InputDecorator(
            decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), suffixIcon: Icon(Icons.arrow_drop_down)),
            child: Text(n == 0 ? 'All' : '$n selected', style: TextStyle(fontSize: 13, color: n == 0 ? AppTheme.textSecondary : AppTheme.primary, fontWeight: n == 0 ? null : FontWeight.w600)),
          ),
        )),
      ]),
    );
  }

  Widget _dateBox(String label, DateTime? v, bool from) => Expanded(
        child: InkWell(
          onTap: () => _pickDate(from),
          child: InputDecorator(
            decoration: InputDecoration(labelText: label, isDense: true, border: const OutlineInputBorder(), suffixIcon: v == null ? const Icon(Icons.calendar_month_outlined, size: 18) : IconButton(icon: const Icon(Icons.clear, size: 16), onPressed: () => setState(() => from ? _from = null : _to = null))),
            child: Text(v == null ? 'No limit' : _dmy.format(v), style: const TextStyle(fontSize: 13)),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Dialog(
      insetPadding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640, maxHeight: 700),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            padding: const EdgeInsets.fromLTRB(20, 14, 12, 14),
            decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border))),
            child: Row(children: [
              const Icon(Icons.emoji_events_outlined, color: AppTheme.primary),
              const SizedBox(width: 8),
              Text(widget.scheme == null ? 'New incentive program' : 'Edit incentive program', style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
              const Spacer(),
              IconButton(icon: const Icon(Icons.close), onPressed: _saving ? null : () => Navigator.pop(context)),
            ]),
          ),
          Flexible(child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              TextField(controller: _name, decoration: const InputDecoration(labelText: 'Scheme name *', border: OutlineInputBorder(), isDense: true)),
              const SizedBox(height: 12),
              Row(children: [_dateBox('From', _from, true), const SizedBox(width: 10), _dateBox('To', _to, false)]),
              const SizedBox(height: 14),
              Row(children: [
                ChoiceChip(label: const Text('Fixed %'), selected: _type == 'fixed', onSelected: (_) => setState(() => _type = 'fixed')),
                const SizedBox(width: 8),
                ChoiceChip(label: const Text('Slab on net sales'), selected: _type == 'slab', onSelected: (_) => setState(() => _type = 'slab')),
              ]),
              const SizedBox(height: 12),
              if (_type == 'fixed')
                SizedBox(width: 200, child: TextField(controller: _fixed, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'Incentive %', suffixText: '%', border: OutlineInputBorder(), isDense: true)))
              else
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(color: const Color(0xFFF1F5F9), borderRadius: BorderRadius.circular(10)),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Text("The dealer's eligible net sales for the period decide the slab. That slab's % applies to ALL of it.", style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                    const SizedBox(height: 8),
                    for (var i = 0; i < _rows.length; i++)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Row(children: [
                          Expanded(child: TextField(controller: _rows[i].from, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'From net sales', border: OutlineInputBorder(), isDense: true, filled: true, fillColor: Colors.white))),
                          const SizedBox(width: 8),
                          Expanded(child: TextField(controller: _rows[i].to, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'To (blank = and above)', border: OutlineInputBorder(), isDense: true, filled: true, fillColor: Colors.white))),
                          const SizedBox(width: 8),
                          SizedBox(width: 90, child: TextField(controller: _rows[i].pct, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: '%', border: OutlineInputBorder(), isDense: true, filled: true, fillColor: Colors.white))),
                          IconButton(icon: const Icon(Icons.delete_outline, size: 18), onPressed: _rows.length == 1 ? null : () => setState(() { _rows.removeAt(i).dispose(); })),
                        ]),
                      ),
                    TextButton.icon(onPressed: () => setState(() => _rows.add(_SlabRow())), icon: const Icon(Icons.add, size: 16), label: const Text('Add slab')),
                  ]),
                ),
              const SizedBox(height: 16),
              const Text('Applies to', style: TextStyle(fontWeight: FontWeight.w700)),
              const SizedBox(height: 8),
              _scopeRow('Customer group', 'customer_group', widget.groups),
              _scopeRow('Route', 'route', widget.routes),
              _scopeRow('Customer', 'customer', widget.customers),
              _scopeRow('Product group', 'main_group', widget.mainGroups),
              const SizedBox(height: 4),
              SwitchListTile(contentPadding: EdgeInsets.zero, dense: true, value: _active, onChanged: (v) => setState(() => _active = v), title: const Text('Active')),
            ]),
          )),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: const BoxDecoration(border: Border(top: BorderSide(color: AppTheme.border))),
            child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
              TextButton(onPressed: _saving ? null : () => Navigator.pop(context), child: const Text('Cancel')),
              const SizedBox(width: 8),
              ElevatedButton.icon(
                onPressed: _saving ? null : _save,
                icon: _saving ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)) : const Icon(Icons.check, size: 18),
                label: const Text('Save scheme'),
              ),
            ]),
          ),
        ]),
      ),
    );
  }
}
