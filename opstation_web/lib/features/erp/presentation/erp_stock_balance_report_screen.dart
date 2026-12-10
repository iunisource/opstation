// ignore_for_file: avoid_web_libraries_in_flutter
import 'dart:html' as html;
import 'package:excel/excel.dart' as xls;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/skeleton_loader.dart';
import '../../../core/layout/main_layout.dart';
import '../../auth/auth_controller.dart';
import '../../intelligence/widgets/searchable_dropdown.dart';

class ErpStockBalanceReportScreen extends ConsumerStatefulWidget {
  const ErpStockBalanceReportScreen({super.key});
  @override
  ConsumerState<ErpStockBalanceReportScreen> createState() => _ErpStockBalanceReportScreenState();
}

class _ErpStockBalanceReportScreenState extends ConsumerState<ErpStockBalanceReportScreen> {
  bool _loading = true;
  List<Map<String, dynamic>> _rows = [];
  List<Map<String, dynamic>> _branches = [];
  String? _branchId; // null = all branches
  DateTime _asOf = DateTime.now();
  bool _hideZero = false;
  // Print an empty "Physical count" column for writing counts by hand.
  bool _countCol = false;
  Map<String, List<Map<String, dynamic>>> _taxonomies = {};
  String? _fMain, _fGroup, _fClass, _fMov, _fSub;
  String _search = '';
  String _sortKey = '';
  bool _sortAsc = true;

  @override
  void initState() {
    super.initState();
    _branchId = ref.read(selectedBranchProvider)?['id'] as String?;
    _load();
  }

  String? get _orgId => ref.read(currentUserProvider)?.orgId;

  Future<void> _load() async {
    final orgId = _orgId;
    if (orgId == null) { setState(() => _loading = false); return; }
    setState(() => _loading = true);
    try {
      final client = Supabase.instance.client;
      final branches = await client.from('branches').select('id, name').eq('org_id', orgId).eq('is_active', true).order('name');
      final taxos = await client.from('product_taxonomies').select().eq('org_id', orgId).order('name');
      final Map<String, List<Map<String, dynamic>>> grouped = {};
      for (final t in (taxos as List)) {
        final m = Map<String, dynamic>.from(t);
        grouped.putIfAbsent(m['taxonomy_type'] as String, () => []).add(m);
      }
      final res = await client.rpc('rpc_stock_balance', params: {
        'p_org_id': orgId,
        'p_branch_id': _branchId,
        'p_as_of': _fmtDate(_asOf),
      });
      final rows = [for (final r in res as List) Map<String, dynamic>.from(r as Map)];
      await _fillTaxonomy(client, orgId, rows);
      setState(() {
        _branches = List<Map<String, dynamic>>.from(branches as List);
        _taxonomies = grouped;
        _rows = rows;
        _loading = false;
      });
    } catch (e) {
      setState(() => _loading = false);
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Failed to load: $e')));
    }
  }

  /// The stock balance rows don't always carry every product group (Sub Group
  /// was missing, so filtering by it showed nothing). Take the groups from the
  /// product itself — matched by id, else SKU, else name.
  Future<void> _fillTaxonomy(SupabaseClient client, String orgId, List<Map<String, dynamic>> rows) async {
    const keys = ['product_main_group', 'product_group', 'product_sub_group', 'product_class', 'product_movement_category'];
    try {
      final byId = <String, Map>{}, bySku = <String, Map>{}, byName = <String, Map>{};
      for (var from = 0; ; from += 1000) {
        final page = await client.from('products')
            .select('id, sku, name, ${keys.join(', ')}')
            .eq('org_id', orgId).order('id').range(from, from + 999) as List;
        for (final p in page) {
          final m = p as Map;
          byId['${m['id']}'] = m;
          final sku = '${m['sku'] ?? ''}'.trim().toLowerCase();
          if (sku.isNotEmpty) bySku[sku] = m;
          byName['${m['name'] ?? ''}'.trim().toLowerCase()] = m;
        }
        if (page.length < 1000) break;
      }
      for (final r in rows) {
        final p = byId['${r['product_id'] ?? r['id'] ?? ''}'] ??
            bySku['${r['sku'] ?? ''}'.trim().toLowerCase()] ??
            byName['${r['product_name'] ?? ''}'.trim().toLowerCase()];
        if (p == null) continue;
        for (final k in keys) {
          r[k] = p[k] ?? r[k]; // the product's own groups (same names as the filters)
        }
      }
    } catch (_) {/* filters just use what the report sent */}
  }

  double _qty(Map<String, dynamic> r) => ((r['on_hand']) as num?)?.toDouble() ?? 0;
  String _qtyStr(double v) => v % 1 == 0 ? v.toInt().toString() : v.toStringAsFixed(2);
  double get _totalQty => _list.fold(0.0, (s, r) => s + _qty(r));

  String _fmtDate(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
  String _fmtDisplay(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';

  List<Map<String, dynamic>> get _list {
    var out = _rows.where((r) {
      if (_hideZero && _qty(r) == 0) return false;
      if (_fMain != null && r['product_main_group'] != _fMain) return false;
      if (_fGroup != null && r['product_group'] != _fGroup) return false;
      if (_fSub != null && r['product_sub_group'] != _fSub) return false;
      if (_fClass != null && r['product_class'] != _fClass) return false;
      if (_fMov != null && r['product_movement_category'] != _fMov) return false;
      if (_search.trim().isNotEmpty) {
        final q = _search.trim().toLowerCase();
        final name = (r['product_name'] as String? ?? '').toLowerCase();
        final sku = (r['sku'] as String? ?? '').toLowerCase();
        if (!name.contains(q) && !sku.contains(q)) return false;
      }
      return true;
    }).toList();
    if (_sortKey.isNotEmpty) {
      final dir = _sortAsc ? 1 : -1;
      out.sort((a, b) {
        final av = a[_sortKey]; final bv = b[_sortKey];
        int c;
        if (av is num && bv is num) { c = av.compareTo(bv); }
        else { c = (av?.toString() ?? '').toLowerCase().compareTo((bv?.toString() ?? '').toLowerCase()); }
        return c * dir;
      });
    }
    return out;
  }

  void _toggleSort(String key) {
    setState(() {
      if (_sortKey != key) { _sortKey = key; _sortAsc = true; }
      else if (_sortAsc) { _sortAsc = false; }
      else { _sortKey = ''; _sortAsc = true; }
    });
  }

  Widget _sortHeader(String label, String key, {bool right = false}) {
    final active = _sortKey == key;
    return InkWell(
      onTap: () => _toggleSort(key),
      child: Row(
        mainAxisAlignment: right ? MainAxisAlignment.end : MainAxisAlignment.start,
        children: [
          Flexible(child: Text(label, textAlign: right ? TextAlign.right : TextAlign.left,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
          if (active) Icon(_sortAsc ? Icons.arrow_upward : Icons.arrow_downward, size: 13, color: AppTheme.textSecondary),
        ],
      ),
    );
  }

  Widget _filterDropdown(String label, String type, String? value, void Function(String?) onChanged) {
    final items = _taxonomies[type] ?? [];
    return SizedBox(width: 190, child: SearchableDropdown(
      label: label,
      value: value,
      allLabel: 'All',
      options: [
        for (final t in items) MapEntry(t['name'] as String?, t['name'] as String),
      ],
      onChanged: onChanged,
    ));
  }

  String get _branchName => _branchId == null
      ? 'All Branches'
      : ((_branches.firstWhere((b) => b['id'] == _branchId, orElse: () => {})['name'] as String?) ?? '-');

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context, initialDate: _asOf,
      firstDate: DateTime(2020), lastDate: DateTime.now(),
    );
    if (picked != null) { setState(() => _asOf = picked); _load(); }
  }

  /// Excel copy of what is on screen: the same filters, search and sort as Print / PDF, with the
  /// quantities as real numbers (so they add up) and the product groups as extra columns.
  void _exportExcel() {
    final list = _list;
    final orgName = ref.read(currentUserProvider)?.orgName ?? 'Opstation';
    final userName = ref.read(currentUserProvider)?.name ?? '-';
    final now = DateTime.now();
    final gen = '${_fmtDisplay(now)} ${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
    final excel = xls.Excel.createExcel();
    const sheetName = 'Stock Balance';
    final sheet = excel[sheetName];
    final def = excel.getDefaultSheet();
    if (def != null && def != sheetName) excel.delete(def);
    xls.TextCellValue t(Object? v) => xls.TextCellValue('${v ?? ''}');
    sheet.appendRow([t('$orgName - Stock Balance Report')]);
    sheet.appendRow([t('Branch: $_branchName  ·  as of ${_fmtDisplay(_asOf)}${_hideZero ? '  ·  on-hand only' : ''}')]);
    sheet.appendRow([t('Generated by $userName  ·  $gen  ·  ${list.length} item(s)')]);
    sheet.appendRow([t('')]);
    sheet.appendRow([
      t('Product'), t('SKU'), t('UOM'), t('On Hand'),
      t('Main group'), t('Group'), t('Sub group'), t('Class'), t('Movement'),
      if (_countCol) t('Physical count'),
    ]);
    for (final r in list) {
      sheet.appendRow([
        t(r['product_name']), t(r['sku']), t(r['uom']), xls.DoubleCellValue(_qty(r)),
        t(r['product_main_group']), t(r['product_group']), t(r['product_sub_group']),
        t(r['product_class']), t(r['product_movement_category']),
        if (_countCol) t(''),
      ]);
    }
    sheet.appendRow([t('Total'), t(''), t(''), xls.DoubleCellValue(_totalQty)]);
    final branch = _branchName.replaceAll(RegExp(r'[^A-Za-z0-9]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');
    excel.save(fileName: 'stock-balance-$branch-${_fmtDate(_asOf).replaceAll('-', '')}.xlsx');
  }

  void _print() {
    final list = _list;
    final orgName = ref.read(currentUserProvider)?.orgName ?? 'Opstation';
    final userName = ref.read(currentUserProvider)?.name ?? '-';
    final now = DateTime.now();
    final gen = '${_fmtDisplay(now)} ${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
    String esc(Object? v) => (v ?? '').toString().replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
    final body = list.map((r) {
      return '<tr>'
          '<td>${esc(r['product_name'])}</td>'
          '<td>${esc(r['sku'])}</td>'
          '<td>${esc(r['uom'])}</td>'
          '<td style="text-align:right">${_qtyStr(_qty(r))}</td>'
          '${_countCol ? '<td class="cnt"></td>' : ''}'
          '</tr>';
    }).join();
    final htmlStr = '<!DOCTYPE html><html><head><meta charset="utf-8"><title>Stock Balance Report</title>'
        '<style>@page{margin:0}'
        'body{font-family:Arial,Helvetica,sans-serif;color:#222;margin:24px}'
        'h1{font-size:18px;margin:0 0 2px}'
        '.muted{color:#666;font-size:12px;margin:2px 0}'
        'table{border-collapse:collapse;width:100%;margin-top:14px;font-size:12px}'
        'th,td{border:1px solid #ddd;padding:6px 8px;text-align:left}'
        'th{background:#f4f5f7}'
        'td.cnt,th.cnt{width:110px}td.cnt{height:20px}'
        '</style></head><body>'
        '<h1>$orgName &mdash; Stock Balance Report</h1>'
        '<div class="muted">Branch: ${esc(_branchName)} &middot; as of ${_fmtDisplay(_asOf)}${_hideZero ? ' &middot; on-hand only' : ''}</div>'
        '<div class="muted">Generated by ${esc(userName)} &middot; $gen &middot; ${list.length} item(s)</div>'
        '<table><thead><tr>'
        '<th>Product</th><th>SKU</th><th>UOM</th><th style="text-align:right">On Hand</th>'
        '${_countCol ? '<th class="cnt">Physical count</th>' : ''}'
        '</tr></thead><tbody>$body</tbody>'
        '<tfoot><tr>'
        '<td colspan="3" style="text-align:right;font-weight:bold;background:#f4f5f7">Total</td>'
        '<td style="text-align:right;font-weight:bold;background:#f4f5f7">${_qtyStr(_totalQty)}</td>'
        '${_countCol ? '<td style="background:#f4f5f7"></td>' : ''}'
        '</tr></tfoot></table>'
        '<script>window.onload=function(){window.print();}</script>'
        '</body></html>';
    final blob = html.Blob([htmlStr], 'text/html;charset=utf-8');
    final url = html.Url.createObjectUrlFromBlob(blob);
    html.window.open(url, '_blank');
    Future.delayed(const Duration(seconds: 4), () => html.Url.revokeObjectUrl(url));
  }

  @override
  Widget build(BuildContext context) {
    final list = _list;
    return Container(
      color: AppTheme.background,
      padding: EdgeInsets.all(MediaQuery.of(context).size.width < 700 ? 16 : 32),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SizedBox(width: double.infinity, child: Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 12,
          runSpacing: 8,
          children: [
            const Text('Stock Balance Report', style: TextStyle(fontSize: 28, fontWeight: FontWeight.w800)),
            Row(mainAxisSize: MainAxisSize.min, children: [
              Checkbox(value: _countCol, onChanged: (v) => setState(() => _countCol = v ?? false), visualDensity: VisualDensity.compact),
              GestureDetector(
                onTap: () => setState(() => _countCol = !_countCol),
                child: const Text('Show empty column in print', style: TextStyle(fontSize: 12.5)),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(onPressed: list.isEmpty ? null : _print, icon: const Icon(Icons.print_outlined, size: 16), label: const Text('Print / PDF')),
              const SizedBox(width: 8),
              OutlinedButton.icon(onPressed: list.isEmpty ? null : _exportExcel, icon: const Icon(Icons.table_chart_outlined, size: 16), label: const Text('Excel')),
            ]),
          ],
        )),
        const SizedBox(height: 4),
        Text('On-hand quantity as of ${_fmtDisplay(_asOf)}. ${list.length} item${list.length == 1 ? '' : 's'}. Generated by ${ref.read(currentUserProvider)?.name ?? '-'}.',
            style: const TextStyle(color: AppTheme.textSecondary)),
        const SizedBox(height: 16),
        Wrap(spacing: 12, runSpacing: 12, crossAxisAlignment: WrapCrossAlignment.center, children: [
          SizedBox(width: 220, child: SearchableDropdown(
            label: 'Branch',
            value: _branchId,
            allLabel: 'All Branches',
            options: [
              for (final b in _branches) MapEntry(b['id'] as String?, b['name'] as String? ?? '-'),
            ],
            onChanged: (v) { setState(() => _branchId = v); _load(); },
          )),
          OutlinedButton.icon(
            onPressed: _pickDate,
            icon: const Icon(Icons.calendar_today_outlined, size: 16),
            label: Text('As of ${_fmtDisplay(_asOf)}'),
          ),
          SizedBox(width: 240, child: TextField(
            decoration: const InputDecoration(
              labelText: 'Search product (name or SKU)', isDense: true,
              prefixIcon: Icon(Icons.search, size: 18),
              contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 10)),
            onChanged: (v) => setState(() => _search = v),
          )),
          _filterDropdown('Main Group', 'main_group', _fMain, (v) => setState(() => _fMain = v)),
          _filterDropdown('Group', 'group', _fGroup, (v) => setState(() => _fGroup = v)),
          _filterDropdown('Sub Group', 'sub_group', _fSub, (v) => setState(() => _fSub = v)),
          _filterDropdown('Class', 'class', _fClass, (v) => setState(() => _fClass = v)),
          _filterDropdown('Movement Category', 'movement_category', _fMov, (v) => setState(() => _fMov = v)),
          if (_fMain != null || _fGroup != null || _fSub != null || _fClass != null || _fMov != null)
            TextButton.icon(onPressed: () => setState(() { _fMain = null; _fGroup = null; _fSub = null; _fClass = null; _fMov = null; }),
                icon: const Icon(Icons.clear, size: 16), label: const Text('Clear filters')),
          FilterChip(
            label: const Text('Hide zero-stock'),
            selected: _hideZero,
            onSelected: (v) => setState(() => _hideZero = v),
          ),
        ]),
        const SizedBox(height: 16),
        Expanded(child: _loading
            ? Container(
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12), border: Border.all(color: AppTheme.border)),
                child: const TableSkeleton(),
              )
            : Container(
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12), border: Border.all(color: AppTheme.border)),
                child: Column(children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                    decoration: const BoxDecoration(color: AppTheme.background, borderRadius: BorderRadius.vertical(top: Radius.circular(12))),
                    child: Row(children: [
                      Expanded(flex: 4, child: _sortHeader('Product', 'product_name')),
                      Expanded(flex: 2, child: _sortHeader('SKU', 'sku')),
                      Expanded(flex: 1, child: _sortHeader('UOM', 'uom')),
                      Expanded(flex: 2, child: _sortHeader('On Hand', 'on_hand', right: true)),
                    ]),
                  ),
                  Expanded(child: list.isEmpty
                      ? const Center(child: Text('No products to show.', style: TextStyle(color: AppTheme.textSecondary)))
                      : ListView.separated(
                          itemCount: list.length,
                          separatorBuilder: (_, __) => const Divider(height: 1),
                          itemBuilder: (_, i) {
                            final r = list[i];
                            final q = _qty(r);
                            return Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 11),
                              child: Row(children: [
                                Expanded(flex: 4, child: Text(r['product_name'] as String? ?? '-', style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13))),
                                Expanded(flex: 2, child: Text(r['sku'] as String? ?? '-', style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary))),
                                Expanded(flex: 1, child: Text(r['uom'] as String? ?? '-', style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary))),
                                Expanded(flex: 2, child: Text(_qtyStr(q), textAlign: TextAlign.right, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: q == 0 ? AppTheme.textSecondary : AppTheme.textPrimary))),
                              ]),
                            );
                          },
                        )),
                  if (list.isNotEmpty) Container(
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                    decoration: const BoxDecoration(
                      color: AppTheme.background,
                      borderRadius: BorderRadius.vertical(bottom: Radius.circular(12)),
                      border: Border(top: BorderSide(color: AppTheme.border)),
                    ),
                    child: Row(children: [
                      const Expanded(flex: 4, child: Text('Total', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13))),
                      const Expanded(flex: 2, child: SizedBox()),
                      const Expanded(flex: 1, child: SizedBox()),
                      Expanded(flex: 2, child: Text(_qtyStr(_totalQty), textAlign: TextAlign.right, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13))),
                    ]),
                  ),
                ]),
              )),
      ]),
    );
  }
}
