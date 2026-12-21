import 'package:excel/excel.dart' as xls;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/utils/friendly_error.dart';
import '../../../core/pdf/pdf_output.dart';
import '../../../core/search/text_search.dart';
import '../../../core/theme/app_theme.dart';
import '../../auth/auth_controller.dart';

/// Dealer Incentive Report: for every dealer (customer) the quantity and value sold and returned in a
/// period, and the net sales, with filters for city, customer, customer group, branch and the product
/// hierarchy. Search, Print / PDF and Excel work on what is on screen.
class ErpDealerIncentiveReportScreen extends ConsumerStatefulWidget {
  const ErpDealerIncentiveReportScreen({super.key});
  @override
  ConsumerState<ErpDealerIncentiveReportScreen> createState() => _State();
}

class _Row {
  final String code, party, city;
  double saleQty = 0, sale = 0, retQty = 0, ret = 0;
  double eligible = 0, notCounted = 0, incentive = 0; // incentive base (net of returns), scheme-excluded sales, incentive amount
  final Set<String> schemes = {};
  _Row(this.code, this.party, this.city);
  double get net => sale - ret;
  double get pct => eligible > 0 ? incentive / eligible * 100 : 0;
}

/// One invoice (or return, negative) line that may earn incentive.
class _Ln {
  final String cid, pid, date;
  final double amt;
  _Ln(this.cid, this.pid, this.amt, this.date);
}

/// One "All / Multi" filter: the chosen keys, and whether Multi is switched on.
class _Scope {
  bool multi = false;
  final Set<String> keys = {};
  bool get active => multi && keys.isNotEmpty;
  void reset() { multi = false; keys.clear(); }
}

class _State extends ConsumerState<ErpDealerIncentiveReportScreen> {
  final _money = NumberFormat('#,##0');
  final _qtyFmt = NumberFormat('#,##0.##');
  final _dmy = DateFormat('dd/MM/yyyy');

  bool _loading = true, _running = false, _ran = false;
  String? _orgId;

  // reference data
  final Map<String, Map<String, dynamic>> _customers = {};
  List<Map<String, dynamic>> _branches = [];
  final Map<String, Map<String, String>> _products = {}; // id -> {n, mg, g, sg}
  List<MapEntry<String, String>> _cityOpts = [], _custOpts = [], _groupOpts = [], _mainOpts = [], _subOpts = [], _grpOpts = [], _prodOpts = [];

  // filters
  DateTimeRange _range = DateTimeRange(
      start: DateTime(DateTime.now().year, DateTime.now().month, 1), end: DateTime.now());
  String _branch = 'accum';
  final _city = _Scope(), _cust = _Scope(), _group = _Scope();
  final _main = _Scope(), _sub = _Scope(), _grp = _Scope(), _prod = _Scope();
  bool _moreProduct = false;
  bool _showFilters = true;

  // result
  List<_Row> _rows = [];
  final _searchCtrl = TextEditingController();
  int _sortCol = 12; // column index in _heads; starts on Incentive
  bool _asc = false;

  @override
  void initState() {
    super.initState();
    _searchCtrl.addListener(() => setState(() {}));
    _loadRefs();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  String _ymd(DateTime d) => DateFormat('yyyy-MM-dd').format(d);
  double _d(dynamic v) => v == null ? 0.0 : (v as num).toDouble();
  void _snack(String m) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  /// Every row of a query, 1000 at a time (a single request is capped at 1000 rows).
  Future<List<Map<String, dynamic>>> _all(Future Function(int from, int to) page) async {
    final out = <Map<String, dynamic>>[];
    for (var from = 0; from < 1000000; from += 1000) {
      final r = await page(from, from + 999) as List;
      for (final e in r) { out.add(Map<String, dynamic>.from(e as Map)); }
      if (r.length < 1000) break;
    }
    return out;
  }

  List<MapEntry<String, String>> _distinct(Iterable<String?> values) {
    final s = values.map((v) => (v ?? '').trim()).where((v) => v.isNotEmpty).toSet().toList()..sort();
    return [for (final v in s) MapEntry(v, v)];
  }

  Future<void> _loadRefs() async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) { setState(() => _loading = false); return; }
    _orgId = orgId;
    try {
      final c = Supabase.instance.client;
      final custs = await _all((a, b) => c.from('customers').select('id, shop_name, code, group_name').eq('org_id', orgId).order('id').range(a, b));
      // "City" is the customer's sales route.
      final routes = await c.from('sales_routes').select('id, name').eq('org_id', orgId);
      final routeName = {for (final r in routes) '${r['id']}': '${r['name'] ?? ''}'.trim()};
      final stops = await _all((a, b) => c.from('route_stops').select('route_id, customer_id').eq('org_id', orgId).order('route_id').order('customer_id').range(a, b));
      final custRoutes = <String, Set<String>>{};
      final custRouteIds = <String, Set<String>>{};
      for (final s in stops) {
        custRouteIds.putIfAbsent('${s['customer_id']}', () => <String>{}).add('${s['route_id']}');
        final n = routeName['${s['route_id']}'];
        if (n == null || n.isEmpty) continue;
        custRoutes.putIfAbsent('${s['customer_id']}', () => <String>{}).add(n);
      }
      for (final r in custs) {
        final names = (custRoutes['${r['id']}'] ?? <String>{}).toList()..sort();
        r['city'] = names.join(', ');
        r['route_ids'] = custRouteIds['${r['id']}'] ?? <String>{};
      }
      final prods = await _all((a, b) => c.from('products').select('id, name, product_main_group, product_group, product_sub_group').eq('org_id', orgId).order('id').range(a, b));
      final branches = await c.from('branches').select('id, name').eq('org_id', orgId).eq('is_active', true).order('name');
      _customers.clear();
      for (final r in custs) { _customers[r['id'] as String] = r; }
      _products.clear();
      for (final p in prods) {
        _products[p['id'] as String] = {
          'n': '${p['name'] ?? ''}',
          'mg': '${p['product_main_group'] ?? ''}'.trim(),
          'g': '${p['product_group'] ?? ''}'.trim(),
          'sg': '${p['product_sub_group'] ?? ''}'.trim(),
        };
      }
      if (!mounted) return;
      setState(() {
        _branches = List<Map<String, dynamic>>.from(branches);
        _cityOpts = _distinct(routeName.values);
        _groupOpts = _distinct(custs.map((r) => r['group_name'] as String?));
        _custOpts = [for (final r in custs) MapEntry(r['id'] as String, '${r['shop_name'] ?? ''}${(r['code'] ?? '').toString().isEmpty ? '' : '  (${r['code']})'}')]
          ..sort((a, b) => a.value.toLowerCase().compareTo(b.value.toLowerCase()));
        _mainOpts = _distinct(_products.values.map((p) => p['mg']));
        _grpOpts = _distinct(_products.values.map((p) => p['g']));
        _subOpts = _distinct(_products.values.map((p) => p['sg']));
        _prodOpts = [for (final e in _products.entries) MapEntry(e.key, e.value['n']!)]
          ..sort((a, b) => a.value.toLowerCase().compareTo(b.value.toLowerCase()));
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loading = false);
      _snack(friendlyError('Could not load', e));
    }
  }

  bool _custOk(String? id) {
    if (id == null) return false;
    final c = _customers[id];
    if (_cust.active && !_cust.keys.contains(id)) return false;
    if (_city.active) {
      final mine = '${c?['city'] ?? ''}'.split(', ').map((e) => e.trim());
      if (!mine.any(_city.keys.contains)) return false;
    }
    if (_group.active && !_group.keys.contains('${c?['group_name'] ?? ''}'.trim())) return false;
    return true;
  }

  bool _prodOk(String? pid) {
    if (!(_main.active || _sub.active || _grp.active || _prod.active)) return true;
    final p = pid == null ? null : _products[pid];
    if (p == null) return false;
    if (_prod.active && !_prod.keys.contains(pid)) return false;
    if (_main.active && !_main.keys.contains(p['mg'])) return false;
    if (_grp.active && !_grp.keys.contains(p['g'])) return false;
    if (_sub.active && !_sub.keys.contains(p['sg'])) return false;
    return true;
  }

  List<List<T>> _chunk<T>(List<T> l, int n) => [for (var i = 0; i < l.length; i += n) l.sublist(i, i + n > l.length ? l.length : i + n)];

  Future<void> _run() async {
    if (_orgId == null) return;
    setState(() => _running = true);
    final c = Supabase.instance.client;
    final from = _ymd(_range.start), to = _ymd(_range.end);
    final agg = <String, _Row>{};
    _Row rowFor(String cid) {
      return agg.putIfAbsent(cid, () {
        final cu = _customers[cid];
        return _Row('${cu?['code'] ?? ''}', '${cu?['shop_name'] ?? '(customer)'}', '${cu?['city'] ?? ''}'.trim());
      });
    }

    final lines = <_Ln>[];
    Future<void> pull(String head, String items, String qtyField, bool isReturn) async {
      final invs = await _all((a, b) {
        var q = c.from(head).select('id, customer_id, voucher_date').eq('org_id', _orgId!).eq('is_voided', false).gte('voucher_date', from).lte('voucher_date', to);
        if (_branch != 'accum') q = q.eq('branch_id', _branch);
        return q.order('id').range(a, b);
      });
      final docCust = <String, String>{}, docDate = <String, String>{};
      for (final i in invs) {
        final cid = i['customer_id'] as String?;
        if (_custOk(cid)) { docCust['${i['id']}'] = cid!; docDate['${i['id']}'] = '${i['voucher_date']}'; }
      }
      final cols = isReturn ? 'id, invoice_id, product_id, $qtyField, line_total' : 'id, invoice_id, product_id, $qtyField, line_total, incentive_excluded, is_foc';
      for (final part in _chunk(docCust.keys.toList(), 100)) {
        final its = await _all((a, b) => c.from(items).select(cols).inFilter('invoice_id', part).order('id').range(a, b));
        for (final it in its) {
          final cid = docCust['${it['invoice_id']}'];
          if (cid == null || !_prodOk(it['product_id'] as String?)) continue;
          final r = rowFor(cid);
          final amt = _d(it['line_total']);
          if (isReturn) {
            r.retQty += _d(it[qtyField]); r.ret += amt;
            lines.add(_Ln(cid, '${it['product_id']}', -amt, docDate['${it['invoice_id']}']!)); // a return reduces what earns incentive
          } else {
            r.saleQty += _d(it[qtyField]); r.sale += amt;
            if (it['incentive_excluded'] == true) { r.notCounted += amt; }
            else if (it['is_foc'] != true) { lines.add(_Ln(cid, '${it['product_id']}', amt, docDate['${it['invoice_id']}']!)); }
          }
        }
      }
    }

    // Incentive programs: which lines fall under which program, then the % (fixed, or the slab reached).
    Future<void> applyIncentives() async {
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
        final cu = _customers[l.cid], pr = _products[l.pid];
        bool ok(String type, bool Function(Set<String>) test) { final k = scopes[type]; return k == null || k.isEmpty || test(k); }
        return ok('customer_group', (k) => k.contains('${cu?['group_name'] ?? ''}'.trim())) &&
            ok('route', (k) => ((cu?['route_ids'] as Set<String>?) ?? <String>{}).any(k.contains)) &&
            ok('customer', (k) => k.contains(l.cid)) &&
            ok('main_group', (k) => k.contains(pr?['mg'] ?? '')) &&
            ok('product', (k) => k.contains(l.pid));
      }
      int specificity(Map<String, dynamic> sc) => (scopesBy['${sc['id']}'] ?? const <String, Set<String>>{}).values.where((v) => v.isNotEmpty).length;

      // each line goes to the single most specific matching scheme (newest wins a tie)
      final base = <String, Map<String, double>>{}; // customer -> scheme -> amount
      for (final l in lines) {
        Map<String, dynamic>? best;
        for (final sc in schemes) {
          if (!matches(sc, l)) continue;
          if (best == null || specificity(sc) > specificity(best)) best = sc;
        }
        final r = agg[l.cid];
        if (r == null) continue;
        r.eligible += l.amt;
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
          if (pct > 0) { r.incentive += total * pct / 100; r.schemes.add('${sc['name'] ?? ''} (${pct.toStringAsFixed(pct % 1 == 0 ? 0 : 2)}%)'); }
        }
      }
    }

    try {
      await pull('sales_invoices', 'sales_invoice_items', 'qty_delivered', false);
      await pull('sales_return_invoices', 'sales_return_invoice_items', 'quantity', true);
      await applyIncentives();
      if (!mounted) return;
      setState(() {
        _rows = agg.values.toList();
        _ran = true;
        _running = false;
        _showFilters = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _running = false);
      _snack(friendlyError('Could not run the report', e));
    }
  }

  void _reset() => setState(() {
        _range = DateTimeRange(start: DateTime(DateTime.now().year, DateTime.now().month, 1), end: DateTime.now());
        _branch = 'accum';
        for (final s in [_city, _cust, _group, _main, _sub, _grp, _prod]) { s.reset(); }
        _rows = [];
        _ran = false;
        _showFilters = true;
        _searchCtrl.clear();
      });

  // ── table ──────────────────────────────────────────────────────────────────
  static const _heads = ['Code', 'Party', 'City', 'Sale Qty', 'Sale', 'Sale Return Qty', 'Sale Return', 'Net Sales', 'Incentive Eligible Sales', 'Not Counted (Scheme)', 'Incentive Program', 'Incentive %', 'Incentive'];
  static const _flex = [2, 5, 3, 2, 2, 2, 2, 2, 3, 3, 4, 2, 3];
  static const _nCols = 13;

  Object _val(_Row r, int i) => [r.code, r.party, r.city, r.saleQty, r.sale, r.retQty, r.ret, r.net, r.eligible, r.notCounted, r.schemes.join(', '), r.pct, r.incentive][i];

  List<_Row> get _visible {
    final q = _searchCtrl.text.trim();
    final l = q.isEmpty ? [..._rows] : _rows.where((r) => matchesQuery('${r.code} ${r.party} ${r.city}', q)).toList();
    l.sort((a, b) {
      final x = _val(a, _sortCol), y = _val(b, _sortCol);
      final c = x is num ? x.compareTo(y as num) : '$x'.toLowerCase().compareTo('$y'.toLowerCase());
      return _asc ? c : -c;
    });
    return l;
  }

  List<double> _totals(List<_Row> l) => [
        l.fold(0.0, (s, r) => s + r.saleQty), l.fold(0.0, (s, r) => s + r.sale),
        l.fold(0.0, (s, r) => s + r.retQty), l.fold(0.0, (s, r) => s + r.ret), l.fold(0.0, (s, r) => s + r.net),
        l.fold(0.0, (s, r) => s + r.eligible), l.fold(0.0, (s, r) => s + r.notCounted), l.fold(0.0, (s, r) => s + r.incentive),
      ];
  String _pctText(double v) => v == 0 ? '-' : '${v.toStringAsFixed(2)}%';

  String _cell(_Row r, int i) {
    final v = _val(r, i);
    if (v is! num) return '$v';
    if (i == 11) return _pctText(v.toDouble());
    return (i == 3 || i == 5) ? _qtyFmt.format(v) : _money.format(v);
  }

  String get _branchName => _branch == 'accum' ? 'Accumulated' : '${_branches.firstWhere((b) => b['id'] == _branch, orElse: () => {'name': _branch})['name']}';

  String get _filterSummary {
    String one(String l, _Scope s, List<MapEntry<String, String>> o) =>
        s.active ? '$l: ${s.keys.length == 1 ? o.firstWhere((e) => e.key == s.keys.first, orElse: () => MapEntry('', s.keys.first)).value : '${s.keys.length} selected'}' : '';
    return [
      '${_dmy.format(_range.start)} - ${_dmy.format(_range.end)}',
      'Branch: $_branchName',
      one('City', _city, _cityOpts), one('Customer', _cust, _custOpts), one('Customer Group', _group, _groupOpts),
      one('Main Group', _main, _mainOpts), one('Sub Group', _sub, _subOpts), one('Group', _grp, _grpOpts), one('Product', _prod, _prodOpts),
    ].where((s) => s.isNotEmpty).join('   |   ');
  }

  // ── export ─────────────────────────────────────────────────────────────────
  void _exportExcel() {
    final rows = _visible, tot = _totals(rows);
    final org = ref.read(currentUserProvider)?.orgName ?? 'Opstation';
    final excel = xls.Excel.createExcel();
    const sheetName = 'Dealer Incentive';
    final sheet = excel[sheetName];
    final def = excel.getDefaultSheet();
    if (def != null && def != sheetName) excel.delete(def);
    xls.ExcelColor c(String hex) => xls.ExcelColor.fromHexString(hex);
    xls.CellIndex at(int col, int row) => xls.CellIndex.indexByColumnRow(columnIndex: col, rowIndex: row);
    final thin = xls.Border(borderStyle: xls.BorderStyle.Thin, borderColorHex: c('#CBD5E1'));
    final head = xls.Border(borderStyle: xls.BorderStyle.Thin, borderColorHex: c('#1E3A8A'));
    xls.CellStyle body({bool zebra = false, bool right = false, bool bold = false, String? fill, xls.NumFormat? fmt}) => xls.CellStyle(
          fontSize: 10,
          bold: bold,
          backgroundColorHex: c(fill ?? (zebra ? '#F1F5F9' : '#FFFFFF')),
          horizontalAlign: right ? xls.HorizontalAlign.Right : xls.HorizontalAlign.Left,
          verticalAlign: xls.VerticalAlign.Center,
          leftBorder: thin, rightBorder: thin, topBorder: thin, bottomBorder: thin,
          numberFormat: fmt ?? xls.NumFormat.standard_0,
        );
    const last = _nCols - 1;
    var r = 0;
    void banner(String text, xls.CellStyle st) {
      sheet.merge(at(0, r), at(last, r), customValue: xls.TextCellValue(text));
      sheet.cell(at(0, r)).cellStyle = st;
      r++;
    }
    banner(org, xls.CellStyle(bold: true, fontSize: 11, fontColorHex: c('#475569')));
    banner('Dealer Incentive Report', xls.CellStyle(bold: true, fontSize: 18, fontColorHex: c('#1E3A8A')));
    banner(_filterSummary, xls.CellStyle(italic: true, fontSize: 9, fontColorHex: c('#64748B')));
    r++;
    final hdr = xls.CellStyle(
      bold: true, fontSize: 10, fontColorHex: c('#FFFFFF'), backgroundColorHex: c('#1E3A8A'),
      horizontalAlign: xls.HorizontalAlign.Center, verticalAlign: xls.VerticalAlign.Center,
      leftBorder: head, rightBorder: head, topBorder: head, bottomBorder: head,
    );
    for (var i = 0; i < _nCols; i++) {
      sheet.cell(at(i, r))
        ..value = xls.TextCellValue(_heads[i])
        ..cellStyle = hdr;
    }
    sheet.setRowHeight(r, 24);
    r++;
    final qtyFmt = xls.NumFormat.custom(formatCode: '#,##0.##');
    final moneyFmt = xls.NumFormat.custom(formatCode: '#,##0');
    final pctFmt = xls.NumFormat.custom(formatCode: '0.00"%"');
    void put(int col, xls.CellValue v, xls.CellStyle st) {
      sheet.cell(at(col, r))
        ..value = v
        ..cellStyle = st;
    }
    for (var k = 0; k < rows.length; k++) {
      final x = rows[k], z = k.isOdd;
      put(0, xls.TextCellValue(x.code), body(zebra: z));
      put(1, xls.TextCellValue(x.party), body(zebra: z));
      put(2, xls.TextCellValue(x.city), body(zebra: z));
      put(3, xls.DoubleCellValue(x.saleQty), body(zebra: z, right: true, fmt: qtyFmt));
      put(4, xls.DoubleCellValue(x.sale), body(zebra: z, right: true, fmt: moneyFmt));
      put(5, xls.DoubleCellValue(x.retQty), body(zebra: z, right: true, fmt: qtyFmt));
      put(6, xls.DoubleCellValue(x.ret), body(zebra: z, right: true, fmt: moneyFmt));
      put(7, xls.DoubleCellValue(x.net), body(zebra: z, right: true, bold: true, fmt: moneyFmt));
      put(8, xls.DoubleCellValue(x.eligible), body(zebra: z, right: true, fmt: moneyFmt));
      put(9, xls.DoubleCellValue(x.notCounted), body(zebra: z, right: true, fmt: moneyFmt));
      put(10, xls.TextCellValue(x.schemes.join(', ')), body(zebra: z));
      put(11, xls.DoubleCellValue(double.parse(x.pct.toStringAsFixed(2))), body(zebra: z, right: true, fmt: pctFmt));
      put(12, xls.DoubleCellValue(x.incentive), body(zebra: z, right: true, bold: true, fmt: moneyFmt));
      r++;
    }
    const tf = '#E2E8F0';
    put(0, xls.TextCellValue('Total'), body(bold: true, fill: tf));
    put(1, xls.TextCellValue(''), body(fill: tf));
    put(2, xls.TextCellValue(''), body(fill: tf));
    for (var i = 0; i < 5; i++) {
      put(3 + i, xls.DoubleCellValue(tot[i]), body(bold: true, right: true, fill: tf, fmt: (i == 0 || i == 2) ? qtyFmt : moneyFmt));
    }
    put(8, xls.DoubleCellValue(tot[5]), body(bold: true, right: true, fill: tf, fmt: moneyFmt));
    put(9, xls.DoubleCellValue(tot[6]), body(bold: true, right: true, fill: tf, fmt: moneyFmt));
    put(10, xls.TextCellValue(''), body(fill: tf));
    put(11, xls.DoubleCellValue(tot[5] > 0 ? double.parse((tot[7] / tot[5] * 100).toStringAsFixed(2)) : 0), body(bold: true, right: true, fill: tf, fmt: pctFmt));
    put(12, xls.DoubleCellValue(tot[7]), body(bold: true, right: true, fill: tf, fmt: moneyFmt));
    const widths = [14.0, 36.0, 20.0, 12.0, 15.0, 15.0, 15.0, 16.0, 18.0, 18.0, 34.0, 12.0, 15.0];
    for (var i = 0; i < _nCols; i++) {
      sheet.setColumnWidth(i, widths[i]);
    }
    excel.save(fileName: 'dealer-incentive-${_ymd(_range.start)}-to-${_ymd(_range.end)}.xlsx');
  }

  Future<void> _printPdf() async {
    final rows = _visible, tot = _totals(rows);
    final org = ref.read(currentUserProvider)?.orgName ?? '';
    final doc = pw.Document();
    doc.addPage(pw.MultiPage(
      pageFormat: PdfPageFormat.a4.landscape,
      margin: const pw.EdgeInsets.all(28),
      footer: (ctx) => pw.Align(
          alignment: pw.Alignment.centerRight,
          child: pw.Text('Page ${ctx.pageNumber} of ${ctx.pagesCount}', style: const pw.TextStyle(fontSize: 8, color: PdfColors.grey600))),
      build: (ctx) => [
        if (org.isNotEmpty) pw.Text(org, style: const pw.TextStyle(fontSize: 11, color: PdfColors.grey700)),
        pw.Text('Dealer Incentive Report', style: pw.TextStyle(fontSize: 18, fontWeight: pw.FontWeight.bold)),
        pw.SizedBox(height: 2),
        pw.Text(_filterSummary, style: const pw.TextStyle(fontSize: 9, color: PdfColors.grey700)),
        pw.SizedBox(height: 10),
        pw.TableHelper.fromTextArray(
          headers: _heads,
          data: [
            for (final r in rows) [for (var i = 0; i < _nCols; i++) _cell(r, i)],
            ['Total', '', '', _qtyFmt.format(tot[0]), _money.format(tot[1]), _qtyFmt.format(tot[2]), _money.format(tot[3]), _money.format(tot[4]),
              _money.format(tot[5]), _money.format(tot[6]), '', _pctText(tot[5] > 0 ? tot[7] / tot[5] * 100 : 0), _money.format(tot[7])],
          ],
          headerStyle: pw.TextStyle(fontSize: 7.5, fontWeight: pw.FontWeight.bold),
          cellStyle: const pw.TextStyle(fontSize: 7.5),
          headerDecoration: const pw.BoxDecoration(color: PdfColors.grey200),
          columnWidths: {for (var i = 0; i < _nCols; i++) i: pw.FlexColumnWidth(_flex[i].toDouble())},
          cellAlignments: {for (var i = 3; i < _nCols; i++) if (i != 10) i: pw.Alignment.centerRight},
          headerAlignments: {for (var i = 3; i < _nCols; i++) if (i != 10) i: pw.Alignment.centerRight},
          rowDecoration: const pw.BoxDecoration(border: pw.Border(bottom: pw.BorderSide(color: PdfColors.grey300, width: 0.5))),
        ),
      ],
    ));
    await outputPdf(await doc.save(), 'Dealer Incentive Report', date: _range.end);
  }

  // ── pickers ────────────────────────────────────────────────────────────────
  Future<void> _pickRange() async {
    final r = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2020),
      lastDate: DateTime(2100),
      initialDateRange: _range,
    );
    if (r != null) setState(() => _range = r);
  }

  Future<void> _pickMulti(String title, List<MapEntry<String, String>> options, _Scope scope) async {
    final work = Set<String>.from(scope.keys);
    final search = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setDlg) {
        final shown = options.where((o) => matchesQuery(o.value, search.text)).toList();
        return AlertDialog(
          title: Text(title, style: const TextStyle(fontSize: 17)),
          content: SizedBox(
            width: 400,
            height: 440,
            child: Column(children: [
              TextField(
                controller: search,
                autofocus: true,
                decoration: const InputDecoration(hintText: 'Search…', prefixIcon: Icon(Icons.search, size: 18), isDense: true, border: OutlineInputBorder()),
                onChanged: (_) => setDlg(() {}),
              ),
              const SizedBox(height: 8),
              Row(children: [
                Text(work.isEmpty ? 'Nothing picked (all)' : '${work.length} of ${options.length} selected', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                const Spacer(),
                TextButton(onPressed: work.isEmpty ? null : () => setDlg(work.clear), child: const Text('Clear', style: TextStyle(fontSize: 12))),
                TextButton(onPressed: shown.isEmpty ? null : () => setDlg(() => work.addAll(shown.map((e) => e.key))), child: const Text('Select shown', style: TextStyle(fontSize: 12))),
              ]),
              const Divider(height: 1),
              Expanded(
                child: shown.isEmpty
                    ? const Center(child: Text('No matches', style: TextStyle(color: AppTheme.textSecondary)))
                    : ListView.builder(
                        itemCount: shown.length,
                        itemBuilder: (_, i) {
                          final o = shown[i];
                          return CheckboxListTile(
                            dense: true,
                            controlAffinity: ListTileControlAffinity.leading,
                            contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                            title: Text(o.value, style: const TextStyle(fontSize: 13), maxLines: 1, overflow: TextOverflow.ellipsis),
                            value: work.contains(o.key),
                            onChanged: (v) => setDlg(() => v == true ? work.add(o.key) : work.remove(o.key)),
                          );
                        },
                      ),
              ),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            ElevatedButton(
              onPressed: () {
                setState(() { scope.keys..clear()..addAll(work); scope.multi = work.isNotEmpty || scope.multi; });
                Navigator.pop(ctx);
              },
              child: const Text('Apply'),
            ),
          ],
        );
      }),
    );
    search.dispose();
  }

  // ── UI ─────────────────────────────────────────────────────────────────────
  static const _blue = Color(0xFF111A73);

  Widget _scopeRow(String label, IconData icon, String hint, List<MapEntry<String, String>> options, _Scope s) {
    final summary = s.keys.isEmpty
        ? hint
        : (s.keys.length == 1 ? options.firstWhere((e) => e.key == s.keys.first, orElse: () => MapEntry('', s.keys.first)).value : '${s.keys.length} selected');
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(children: [
        SizedBox(width: 130, child: Row(children: [
          Flexible(child: Text(label, style: const TextStyle(fontSize: 13.5))),
          const SizedBox(width: 4),
          Icon(icon, size: 15, color: AppTheme.textSecondary),
        ])),
        SizedBox(
          width: 340,
          child: InkWell(
            onTap: s.multi && options.isNotEmpty ? () => _pickMulti(label, options, s) : null,
            child: InputDecorator(
              decoration: InputDecoration(
                isDense: true,
                filled: true,
                fillColor: s.multi ? Colors.white : const Color(0xFFEEF0F5),
                border: const OutlineInputBorder(),
                suffixIcon: s.multi ? const Icon(Icons.arrow_drop_down) : null,
              ),
              child: Text(summary, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: s.keys.isEmpty ? AppTheme.textSecondary : AppTheme.primary, fontWeight: s.keys.isEmpty ? null : FontWeight.w600)),
            ),
          ),
        ),
        const SizedBox(width: 10),
        _radio('All', !s.multi, () => setState(() { s.multi = false; s.keys.clear(); })),
        _radio('Multi', s.multi, () {
          setState(() => s.multi = true);
          if (options.isNotEmpty) _pickMulti(label, options, s);
        }),
      ]),
    );
  }

  Widget _radio(String t, bool on, VoidCallback tap) => InkWell(
        onTap: tap,
        borderRadius: BorderRadius.circular(6),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(on ? Icons.radio_button_checked : Icons.radio_button_unchecked, size: 18, color: AppTheme.primary),
            const SizedBox(width: 5),
            Text(t, style: const TextStyle(fontSize: 13, color: AppTheme.primary, fontWeight: FontWeight.w600)),
          ]),
        ),
      );

  Widget _filterCard() {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Row(children: [
            const SizedBox(width: 130, child: Text('Date Range', style: TextStyle(fontSize: 13.5))),
            SizedBox(
              width: 340,
              child: InkWell(
                onTap: _pickRange,
                child: InputDecorator(
                  decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), suffixIcon: Icon(Icons.calendar_month_outlined, size: 18)),
                  child: Text('${_dmy.format(_range.start)} - ${_dmy.format(_range.end)}', style: const TextStyle(fontSize: 13)),
                ),
              ),
            ),
          ]),
        ),
        _scopeRow('City', Icons.location_city_outlined, 'Select Route', _cityOpts, _city),
        _scopeRow('Customer', Icons.person_outline, 'Select Customer', _custOpts, _cust),
        _scopeRow('Customer Group', Icons.groups_outlined, 'Select Customer Group', _groupOpts, _group),
        Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Row(children: [
            const SizedBox(width: 130, child: Text('Branch', style: TextStyle(fontSize: 13.5))),
            SizedBox(
              width: 340,
              child: DropdownButtonFormField<String>(
                value: _branch,
                isExpanded: true,
                decoration: const InputDecoration(isDense: true, border: OutlineInputBorder()),
                items: [
                  const DropdownMenuItem(value: 'accum', child: Text('Accumulated')),
                  for (final b in _branches) DropdownMenuItem(value: b['id'] as String, child: Text('${b['name']}', overflow: TextOverflow.ellipsis)),
                ],
                onChanged: (v) => setState(() => _branch = v ?? 'accum'),
              ),
            ),
            const SizedBox(width: 18),
            TextButton.icon(
              onPressed: () => setState(() => _moreProduct = !_moreProduct),
              icon: Icon(_moreProduct ? Icons.expand_less : Icons.expand_more, size: 18),
              label: Text('More Product Options${(_main.active || _sub.active || _grp.active || _prod.active) ? ' •' : ''}'),
            ),
          ]),
        ),
        if (_moreProduct)
          Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 2),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _scopeRow('Main Group', Icons.folder_outlined, 'Select Main Group', _mainOpts, _main),
              _scopeRow('Sub Group', Icons.folder_open_outlined, 'Select Sub Group', _subOpts, _sub),
              _scopeRow('Group', Icons.category_outlined, 'Select Group', _grpOpts, _grp),
              _scopeRow('Product', Icons.shopping_cart_outlined, 'Select Product', _prodOpts, _prod),
            ]),
          ),
        const SizedBox(height: 6),
        Row(children: [
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: _blue, foregroundColor: Colors.white, shape: const RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(3)))),
            onPressed: _running ? null : _run,
            child: _running
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                : const Text('Load Report'),
          ),
          const SizedBox(width: 8),
          OutlinedButton(onPressed: _running ? null : _reset, child: const Text('Reset')),
        ]),
        const SizedBox(height: 6),
      ]),
    );
  }

  Widget _summaryBar() => Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
        child: Row(children: [
          Expanded(child: Text(_filterSummary, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary))),
          TextButton.icon(onPressed: () => setState(() => _showFilters = true), icon: const Icon(Icons.tune, size: 16), label: const Text('Edit filters')),
        ]),
      );

  Widget _cellText(String t, int col, {bool bold = false, Color? color}) => Expanded(
        flex: _flex[col],
        child: Text(t, maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: (col >= 3 && col != 10) ? TextAlign.right : TextAlign.left,
            style: TextStyle(fontSize: 13, fontWeight: bold ? FontWeight.w700 : null, color: color)),
      );

  Widget _header() => Container(
        color: _blue,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
        child: Row(children: [
          for (var i = 0; i < _nCols; i++)
            Expanded(
              flex: _flex[i],
              child: InkWell(
                onTap: () => setState(() {
                  if (_sortCol == i) { _asc = !_asc; } else { _sortCol = i; _asc = i < 3 || i == 10; }
                }),
                child: Row(mainAxisAlignment: (i >= 3 && i != 10) ? MainAxisAlignment.end : MainAxisAlignment.start, children: [
                  Flexible(child: Text(_heads[i], maxLines: 2, overflow: TextOverflow.ellipsis, textAlign: (i >= 3 && i != 10) ? TextAlign.right : TextAlign.left, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 12))),
                  if (_sortCol == i) Icon(_asc ? Icons.arrow_upward : Icons.arrow_downward, size: 13, color: Colors.white70),
                ]),
              ),
            ),
        ]),
      );

  Widget _results() {
    final rows = _visible, tot = _totals(rows);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        SizedBox(
          width: 340,
          child: TextField(
            controller: _searchCtrl,
            decoration: InputDecoration(
              hintText: 'Search code, party or city…',
              prefixIcon: const Icon(Icons.search, size: 20),
              isDense: true,
              border: const OutlineInputBorder(),
              suffixIcon: _searchCtrl.text.isEmpty ? null : IconButton(icon: const Icon(Icons.clear, size: 18), onPressed: _searchCtrl.clear),
            ),
          ),
        ),
        const SizedBox(width: 14),
        Text('${rows.length} dealer${rows.length == 1 ? '' : 's'}', style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary)),
        const Spacer(),
        OutlinedButton.icon(onPressed: rows.isEmpty ? null : _printPdf, icon: const Icon(Icons.picture_as_pdf_outlined, size: 18), label: const Text('Print / PDF')),
        const SizedBox(width: 8),
        OutlinedButton.icon(onPressed: rows.isEmpty ? null : _exportExcel, icon: const Icon(Icons.table_chart_outlined, size: 18), label: const Text('Excel')),
      ]),
      const SizedBox(height: 10),
      _header(),
      Expanded(
        child: rows.isEmpty
            ? const Center(child: Text('No sales or returns match these filters.', style: TextStyle(color: AppTheme.textSecondary)))
            : Container(
                decoration: BoxDecoration(border: Border.all(color: AppTheme.border)),
                child: ListView.separated(
                  itemCount: rows.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (_, i) {
                    final r = rows[i];
                    return Container(
                      color: i.isOdd ? const Color(0xFFFAFBFD) : Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                      child: Row(children: [
                        for (var c = 0; c < _nCols; c++) _cellText(_cell(r, c), c, bold: c == 7 || c == 12, color: c == 6 && r.ret > 0 ? Colors.orange.shade800 : (c == 9 && r.notCounted > 0 ? Colors.orange.shade800 : (c == 12 && r.incentive > 0 ? Colors.green.shade800 : null))),
                      ]),
                    );
                  },
                ),
              ),
      ),
      Container(
        color: const Color(0xFFEEF0F5),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(children: [
          _cellText('Total', 0, bold: true),
          _cellText('', 1),
          _cellText('', 2),
          _cellText(_qtyFmt.format(tot[0]), 3, bold: true),
          _cellText(_money.format(tot[1]), 4, bold: true),
          _cellText(_qtyFmt.format(tot[2]), 5, bold: true),
          _cellText(_money.format(tot[3]), 6, bold: true),
          _cellText(_money.format(tot[4]), 7, bold: true),
          _cellText(_money.format(tot[5]), 8, bold: true),
          _cellText(_money.format(tot[6]), 9, bold: true),
          _cellText('', 10),
          _cellText(_pctText(tot[5] > 0 ? tot[7] / tot[5] * 100 : 0), 11, bold: true),
          _cellText(_money.format(tot[7]), 12, bold: true),
        ]),
      ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      color: AppTheme.background,
      padding: const EdgeInsets.all(24),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Dealer Incentive Report', style: TextStyle(fontSize: _ran ? 20 : 26, fontWeight: FontWeight.w800)),
        const SizedBox(height: 12),
        if (_loading)
          const Expanded(child: Center(child: CircularProgressIndicator()))
        else if (_ran && !_showFilters) ...[
          _summaryBar(),
          const SizedBox(height: 12),
          Expanded(child: _results()),
        ] else
          Expanded(child: SingleChildScrollView(child: Align(alignment: Alignment.topLeft, child: _filterCard()))),
      ]),
    );
  }
}
