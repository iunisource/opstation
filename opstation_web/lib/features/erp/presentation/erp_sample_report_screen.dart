import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/layout/main_layout.dart' show sampleOverdueCountProvider;
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';
import '../../auth/auth_controller.dart';

/// Sales → Sample Report (SQL 562): every sample that was given out, what is still out, who is
/// overdue, with Record return and Copy to SO.
class ErpSampleReportScreen extends ConsumerStatefulWidget {
  const ErpSampleReportScreen({super.key});
  @override
  ConsumerState<ErpSampleReportScreen> createState() => _ErpSampleReportScreenState();
}

String _plain(num v) => v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(2);

class _ErpSampleReportScreenState extends ConsumerState<ErpSampleReportScreen> {
  bool _loading = true;
  String? _error;
  List<Map<String, dynamic>> _rows = [];
  String _status = 'outstanding'; // outstanding | overdue | returned | converted | all
  DateTimeRange? _range;
  final _search = TextEditingController();
  bool _busy = false;

  String? get _orgId => ref.read(currentUserProvider)?.orgId;

  @override
  void initState() {
    super.initState();
    _range = DateTimeRange(start: DateTime.now().subtract(const Duration(days: 90)), end: DateTime.now());
    _search.addListener(() => setState(() {}));
    _load();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _snack(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating));
  }

  Future<void> _load() async {
    final orgId = _orgId;
    if (orgId == null) { setState(() => _loading = false); return; }
    setState(() { _loading = true; _error = null; });
    try {
      // "Still out" views look at everything open, whatever the date; the others use the date range.
      final open = _status == 'outstanding' || _status == 'overdue';
      final fmt = DateFormat('yyyy-MM-dd');
      final res = await Supabase.instance.client.rpc('sample_issues_list', params: {
        'p_org': orgId,
        'p_from': open || _range == null ? null : fmt.format(_range!.start),
        'p_to': open || _range == null ? null : fmt.format(_range!.end),
        'p_customer': null,
        'p_only_open': open,
      });
      if (!mounted) return;
      setState(() {
        _rows = List<Map<String, dynamic>>.from((res as List).map((e) => Map<String, dynamic>.from(e as Map)));
        _loading = false;
      });
    } catch (e) {
      if (mounted) setState(() { _loading = false; _error = friendlyError('Could not load samples', e); });
    }
  }

  List<Map<String, dynamic>> get _shown {
    final q = _search.text.trim().toLowerCase();
    return _rows.where((r) {
      if (_status == 'overdue' && r['overdue'] != true) return false;
      if (_status == 'returned' && r['status'] != 'returned') return false;
      if (_status == 'converted' && r['status'] != 'converted') return false;
      if (q.isEmpty) return true;
      final hay = StringBuffer()
        ..write('${r['voucher_number']} ${r['customer_name']} ${r['customer_code']} ${r['remark']} ${r['so_number'] ?? ''} ');
      for (final i in (r['items'] as List? ?? const [])) { hay.write('${(i as Map)['name']} ${i['sku']} '); }
      return hay.toString().toLowerCase().contains(q);
    }).toList();
  }

  double _out(Map<String, dynamic> r) => (r['items'] as List? ?? const []).fold<double>(
      0, (s, i) => s + (((i as Map)['quantity'] as num?)?.toDouble() ?? 0) - ((i['returned_qty'] as num?)?.toDouble() ?? 0));

  Future<void> _recordReturn(Map<String, dynamic> r) async {
    final items = [for (final i in (r['items'] as List)) Map<String, dynamic>.from(i as Map)]
        .where((i) => ((i['quantity'] as num) - (i['returned_qty'] as num)) > 0).toList();
    final ctrls = {
      for (final i in items) '${i['id']}': TextEditingController(text: _plain((i['quantity'] as num) - (i['returned_qty'] as num)))
    };
    final remark = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Record return — ${r['voucher_number']}'),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${r['customer_name']}', style: const TextStyle(fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              const Text('Enter what came back. It goes into the stock of the branch it was issued from.',
                  style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
              const SizedBox(height: 12),
              for (final i in items)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(children: [
                    Expanded(
                      child: Text('${i['name']}\nout: ${_plain((i['quantity'] as num) - (i['returned_qty'] as num))} ${i['uom'] ?? ''}',
                          style: const TextStyle(fontSize: 13)),
                    ),
                    SizedBox(
                      width: 90,
                      child: TextField(
                        controller: ctrls['${i['id']}'],
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), labelText: 'Returned'),
                      ),
                    ),
                  ]),
                ),
              const SizedBox(height: 4),
              TextField(
                controller: remark,
                decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), labelText: 'Remark (optional)'),
              ),
            ]),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('Return to stock')),
        ],
      ),
    );
    if (ok != true) return;
    final lines = <Map<String, dynamic>>[];
    for (final i in items) {
      final q = double.tryParse(ctrls['${i['id']}']!.text.trim()) ?? 0;
      if (q > 0) lines.add({'item_id': i['id'], 'quantity': q});
    }
    if (lines.isEmpty) { _snack('Enter a quantity to return'); return; }
    setState(() => _busy = true);
    try {
      await Supabase.instance.client.rpc('sample_return_create', params: {
        'p_org': _orgId, 'p_sample': r['id'], 'p_remark': remark.text.trim(), 'p_items': lines,
      });
      _snack('Return recorded — stock is back in ${r['branch_name'] ?? 'the branch'}');
      ref.invalidate(sampleOverdueCountProvider);
      await _load();
    } catch (e) {
      _snack(friendlyError('That did not save', e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _copyToSo(Map<String, dynamic> r) async {
    final out = _out(r);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Copy to Sales Order'),
        content: Text('The ${_plain(out)} unit(s) still out on ${r['voucher_number']} go back into '
            '${r['branch_name'] ?? 'the branch'} stock, and a draft Sales Order is created for ${r['customer_name']} '
            'with the same products. This sample is then closed as “converted”.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('Create Sales Order')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      final res = await Supabase.instance.client
          .rpc('sample_copy_to_so', params: {'p_org': _orgId, 'p_sample': r['id']});
      final soId = res is Map ? '${res['so_id']}' : '';
      final soNo = res is Map ? '${res['so_number']}' : '';
      ref.invalidate(sampleOverdueCountProvider);
      _snack('Sales Order $soNo created (draft)');
      if (mounted && soId.isNotEmpty) context.go('/erp/sales?focus=$soId');
    } catch (e) {
      _snack(friendlyError('That did not save', e));
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _chip(String key, String label) => ChoiceChip(
        label: Text(label, style: const TextStyle(fontSize: 12)),
        selected: _status == key,
        onSelected: (_) { setState(() => _status = key); _load(); },
      );

  ({String text, Color color}) _statusStyle(Map<String, dynamic> r) {
    switch ('${r['status']}') {
      case 'returned': return (text: 'Returned', color: AppTheme.success);
      case 'converted': return (text: 'Converted to SO', color: AppTheme.primary);
      case 'partly_returned': return (text: 'Partly returned', color: Colors.orange.shade800);
      default: return (text: 'Out with customer', color: Colors.orange.shade800);
    }
  }

  Widget _card(Map<String, dynamic> r) {
    final st = _statusStyle(r);
    final overdue = r['overdue'] == true;
    final items = [for (final i in (r['items'] as List? ?? const [])) Map<String, dynamic>.from(i as Map)];
    final returns = [for (final x in (r['returns'] as List? ?? const [])) Map<String, dynamic>.from(x as Map)];
    final open = r['status'] == 'issued' || r['status'] == 'partly_returned';
    String d(dynamic v) {
      final t = v == null ? null : DateTime.tryParse('$v');
      return t == null ? '-' : DateFormat('d MMM yyyy').format(t);
    }

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: overdue ? AppTheme.danger.withOpacity(0.5) : AppTheme.border),
      ),
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          tilePadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
          childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          title: Row(children: [
            Text('${r['voucher_number']}', style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13)),
            const SizedBox(width: 10),
            Expanded(
              child: Text('${r['customer_name'] ?? '-'}', overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
            ),
            if (overdue)
              Container(
                margin: const EdgeInsets.only(right: 8),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(color: AppTheme.danger.withOpacity(0.1), borderRadius: BorderRadius.circular(10)),
                child: Text('Overdue ${r['days_overdue']}d',
                    style: const TextStyle(color: AppTheme.danger, fontSize: 11, fontWeight: FontWeight.w700)),
              ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              decoration: BoxDecoration(color: st.color.withOpacity(0.12), borderRadius: BorderRadius.circular(10)),
              child: Text(st.text, style: TextStyle(color: st.color, fontSize: 11, fontWeight: FontWeight.w700)),
            ),
          ]),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Text(
                '${d(r['issue_date'])} · ${r['branch_name'] ?? ''}'
                '${r['due_date'] != null ? ' · return by ${d(r['due_date'])}' : ' · no return date'}'
                '${open ? ' · ${_plain(_out(r))} still out' : ''}\n${r['remark']}',
                style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
          ),
          children: [
            Table(
              columnWidths: const {0: FlexColumnWidth(4), 1: FlexColumnWidth(1), 2: FlexColumnWidth(1), 3: FlexColumnWidth(1)},
              children: [
                const TableRow(children: [
                  Padding(padding: EdgeInsets.symmetric(vertical: 4), child: Text('Product', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700))),
                  Text('Issued', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700)),
                  Text('Returned', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700)),
                  Text('Still out', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700)),
                ]),
                for (final i in items)
                  TableRow(children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Text('${i['name'] ?? '-'}${(i['sku'] ?? '').toString().isEmpty ? '' : '  (${i['sku']})'}',
                          style: const TextStyle(fontSize: 12)),
                    ),
                    Text('${_plain(i['quantity'] as num)} ${i['uom'] ?? ''}', style: const TextStyle(fontSize: 12)),
                    Text(_plain(i['returned_qty'] as num), style: const TextStyle(fontSize: 12)),
                    Text(_plain((i['quantity'] as num) - (i['returned_qty'] as num)),
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                  ]),
              ],
            ),
            if (returns.isNotEmpty) ...[
              const SizedBox(height: 8),
              for (final x in returns)
                Text(
                    '${x['kind'] == 'converted' ? 'Converted' : 'Returned'} ${_plain(x['qty'] as num)} on ${d(x['return_date'])}'
                    '${x['by'] != null ? ' by ${x['by']}' : ''}${(x['remark'] ?? '').toString().isEmpty ? '' : ' — ${x['remark']}'}',
                    style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
            ],
            const SizedBox(height: 4),
            Text('Issued by ${r['created_by_name'] ?? '-'}', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
            const SizedBox(height: 8),
            Wrap(spacing: 8, runSpacing: 6, children: [
              if (open)
                ElevatedButton.icon(
                  onPressed: _busy ? null : () => _recordReturn(r),
                  icon: const Icon(Icons.assignment_return_outlined, size: 16),
                  label: const Text('Record return'),
                ),
              if (open)
                OutlinedButton.icon(
                  onPressed: _busy ? null : () => _copyToSo(r),
                  icon: const Icon(Icons.copy_all_outlined, size: 16),
                  label: const Text('Copy to SO'),
                ),
              if (r['so_id'] != null)
                TextButton.icon(
                  onPressed: () => context.go('/erp/sales?focus=${r['so_id']}'),
                  icon: const Icon(Icons.open_in_new, size: 16),
                  label: Text('Open ${r['so_number'] ?? 'Sales Order'}'),
                ),
            ]),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final narrow = MediaQuery.of(context).size.width < 760;
    final rows = _shown;
    final overdueN = _rows.where((r) => r['overdue'] == true).length;
    final open = _status == 'outstanding' || _status == 'overdue';
    return Container(
      color: AppTheme.background,
      padding: EdgeInsets.all(narrow ? 16 : 32),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(
            child: Text('Sample Report', style: TextStyle(fontSize: narrow ? 22 : 28, fontWeight: FontWeight.w800)),
          ),
          ElevatedButton.icon(
            onPressed: () => context.go('/erp/sample-issuance'),
            icon: const Icon(Icons.add, size: 18),
            label: const Text('Issue samples'),
          ),
        ]),
        const SizedBox(height: 4),
        Text(
            '${rows.length} sample${rows.length == 1 ? '' : 's'}'
            '${overdueN > 0 ? ' · $overdueN overdue' : ''}',
            style: const TextStyle(color: AppTheme.textSecondary)),
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
          _chip('outstanding', 'Still out'),
          _chip('overdue', 'Overdue'),
          _chip('returned', 'Returned'),
          _chip('converted', 'Converted to SO'),
          _chip('all', 'All'),
          if (!open)
            OutlinedButton.icon(
              onPressed: () async {
                final r = await showDateRangePicker(
                    context: context, firstDate: DateTime(2020), lastDate: DateTime.now().add(const Duration(days: 1)), initialDateRange: _range);
                if (r != null) { setState(() => _range = r); _load(); }
              },
              icon: const Icon(Icons.date_range, size: 16),
              label: Text(_range == null
                  ? 'All dates'
                  : '${DateFormat('d MMM').format(_range!.start)} – ${DateFormat('d MMM yyyy').format(_range!.end)}'),
            ),
          SizedBox(
            width: 260,
            child: TextField(
              controller: _search,
              decoration: const InputDecoration(
                  hintText: 'Search customer, product, remark, SMP no.', prefixIcon: Icon(Icons.search, size: 18),
                  isDense: true, border: OutlineInputBorder()),
            ),
          ),
          IconButton(tooltip: 'Refresh', icon: const Icon(Icons.refresh), onPressed: _load),
        ]),
        const SizedBox(height: 14),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _error != null
                  ? Center(child: Text(_error!, style: const TextStyle(color: AppTheme.danger)))
                  : rows.isEmpty
                      ? Center(
                          child: Text(_status == 'outstanding' ? 'No samples are out right now.' : 'No samples match.',
                              style: const TextStyle(color: AppTheme.textSecondary)))
                      : ListView(children: [for (final r in rows) _card(r)]),
        ),
      ]),
    );
  }
}
