import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:intl/intl.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/saving_overlay.dart';
import '../../auth/auth_controller.dart';
import '../../../core/utils/friendly_error.dart';
import '../../../core/widgets/responsive.dart';
import 'package:opstation_web/core/pdf/pdf_output.dart';

/// Dispatch Summary — what left the warehouse (Delivery Orders) over a period,
/// summarised customer-wise and product-wise. Quantities only: DO lines carry
/// dispatched quantity; pricing happens at the invoice, not the dispatch.
class ErpDispatchSummaryScreen extends ConsumerStatefulWidget {
  const ErpDispatchSummaryScreen({super.key});
  @override
  ConsumerState<ErpDispatchSummaryScreen> createState() => _ErpDispatchSummaryScreenState();
}

class _ErpDispatchSummaryScreenState extends ConsumerState<ErpDispatchSummaryScreen> {
  bool _loading = true;
  DateTime _from = DateTime.now().subtract(const Duration(days: 30));
  DateTime _to = DateTime.now();
  String _view = 'register'; // register | customer | product (Register is the default view)
  String _branch = 'all';
  String _search = '';
  bool _filtersOpen = false; // phone view: filters are collapsed by default

  List<Map<String, dynamic>> _branches = [];
  final Map<String, Map<String, dynamic>> _productMap = {}; // id -> {name, sku, uom}
  List<Map<String, dynamic>> _lines = []; // raw dispatched lines in range
  // Set only while building a print, so the aggregations below use the DO range.
  List<Map<String, dynamic>>? _rangeLines;
  List<Map<String, dynamic>> get _src => _rangeLines ?? _lines;

  final _qtyFmt = NumberFormat('#,##0.##');

  String? get _orgId => ref.read(currentUserProvider)?.orgId;
  String _ymd(DateTime d) => DateFormat('yyyy-MM-dd').format(d);

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    final orgId = _orgId;
    if (orgId == null) return;
    try {
      final client = Supabase.instance.client;
      final res = await Future.wait([
        client.from('branches').select('id, name').eq('org_id', orgId).eq('is_active', true).order('name'),
        client.from('products').select('id, name, sku, base_uom_id').eq('org_id', orgId).limit(20000),
        client.from('uoms').select('id, abbreviation').eq('org_id', orgId),
      ]);
      final uomMap = {for (final u in res[2] as List) u['id'] as String: (u['abbreviation'] as String? ?? '')};
      _productMap.clear();
      for (final p in res[1] as List) {
        _productMap[p['id'] as String] = {
          'name': p['name'] ?? '', 'sku': p['sku'] ?? '', 'uom': uomMap[p['base_uom_id']] ?? '',
        };
      }
      _branches = List<Map<String, dynamic>>.from(res[0] as List);
    } catch (_) {}
    await _load();
  }

  Future<void> _load() async {
    final orgId = _orgId;
    if (orgId == null) return;
    setState(() => _loading = true);
    try {
      final client = Supabase.instance.client;
      var q = client
          .from('delivery_order_items')
          .select('qty_delivered, is_foc, product_id, delivery_order_id, '
              'delivery_orders!inner(voucher_number, voucher_date, customer_id, branch_id, is_voided, status, org_id, customers(shop_name, code))')
          .eq('delivery_orders.org_id', orgId)
          .gte('delivery_orders.voucher_date', _ymd(_from))
          .lte('delivery_orders.voucher_date', _ymd(_to));
      if (_branch != 'all') q = q.eq('delivery_orders.branch_id', _branch);
      final res = await q;
      final rows = <Map<String, dynamic>>[];
      for (final r in res as List) {
        final doh = r['delivery_orders'] as Map<String, dynamic>?;
        if (doh == null) continue;
        if (doh['is_voided'] == true) continue;
        if ((doh['status'] as String?) == 'cancelled') continue;
        final qty = (r['qty_delivered'] as num?)?.toDouble() ?? 0;
        if (qty <= 0) continue;
        rows.add({
          'qty': qty,
          'is_foc': r['is_foc'] == true,
          'product_id': r['product_id'] as String?,
          'do_id': r['delivery_order_id'] as String?,
          'voucher_number': doh['voucher_number'] as String? ?? '',
          'date': doh['voucher_date'] as String? ?? '',
          'branch_id': doh['branch_id'] as String?,
          'customer_id': doh['customer_id'] as String?,
          'customer_name': (doh['customers'] as Map?)?['shop_name'] as String? ?? 'Walk-in',
          'customer_code': (doh['customers'] as Map?)?['code'] as String? ?? '',
        });
      }
      if (!mounted) return;
      setState(() { _lines = rows; _loading = false; });
    } catch (e) {
      if (mounted) setState(() => _loading = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('Could not load dispatch summary', e))));
    }
  }

  // Aggregations -----------------------------------------------------------
  List<Map<String, dynamic>> get _customerRows {
    final Map<String, Map<String, dynamic>> m = {};
    for (final r in _src) {
      final key = (r['customer_id'] as String?) ?? 'walkin';
      final a = m.putIfAbsent(key, () => {
            'name': r['customer_name'], 'code': r['customer_code'],
            'qty': 0.0, 'foc': 0.0, 'dos': <String>{}, 'prods': <String>{},
          });
      a['qty'] = (a['qty'] as double) + (r['qty'] as double);
      if (r['is_foc'] == true) a['foc'] = (a['foc'] as double) + (r['qty'] as double);
      if (r['do_id'] != null) (a['dos'] as Set).add(r['do_id']);
      if (r['product_id'] != null) (a['prods'] as Set).add(r['product_id']);
    }
    final rows = m.values.map((a) => {
          'name': a['name'], 'code': a['code'],
          'qty': a['qty'], 'foc': a['foc'],
          'dos': (a['dos'] as Set).length, 'prods': (a['prods'] as Set).length,
        }).toList()
      ..sort((x, y) => (y['qty'] as double).compareTo(x['qty'] as double));
    return _applySearch(rows, (r) => '${r['name']} ${r['code']}');
  }

  List<Map<String, dynamic>> get _productRows {
    final Map<String, Map<String, dynamic>> m = {};
    for (final r in _src) {
      final key = (r['product_id'] as String?) ?? 'unknown';
      final pm = _productMap[key] ?? const {};
      final a = m.putIfAbsent(key, () => {
            'name': pm['name'] ?? '(unknown)', 'sku': pm['sku'] ?? '', 'uom': pm['uom'] ?? '',
            'qty': 0.0, 'foc': 0.0, 'custs': <String>{}, 'dos': <String>{},
          });
      a['qty'] = (a['qty'] as double) + (r['qty'] as double);
      if (r['is_foc'] == true) a['foc'] = (a['foc'] as double) + (r['qty'] as double);
      if (r['customer_id'] != null) (a['custs'] as Set).add(r['customer_id']);
      if (r['do_id'] != null) (a['dos'] as Set).add(r['do_id']);
    }
    final rows = m.values.map((a) => {
          'name': a['name'], 'sku': a['sku'], 'uom': a['uom'],
          'qty': a['qty'], 'foc': a['foc'],
          'custs': (a['custs'] as Set).length, 'dos': (a['dos'] as Set).length,
        }).toList()
      ..sort((x, y) => (y['qty'] as double).compareTo(x['qty'] as double));
    return _applySearch(rows, (r) => '${r['name']} ${r['sku']}');
  }

  String _branchName(String? id) => id == null ? '' : (_branches.firstWhere((b) => b['id'] == id, orElse: () => const {})['name'] as String? ?? '');

  // Line-level dispatch register: one row per dispatched DO line.
  List<Map<String, dynamic>> get _registerRows {
    final rows = _src.map((r) {
      final pm = _productMap[r['product_id']] ?? const {};
      return {
        'voucher_number': r['voucher_number'] ?? '',
        'date': r['date'] ?? '',
        'party': r['customer_name'] ?? '',
        'product': pm['name'] ?? '(unknown)',
        'sku': pm['sku'] ?? '',
        'qty': r['qty'] as double,
        'foc': r['is_foc'] == true,
        'branch': _branchName(r['branch_id'] as String?),
      };
    }).toList()
      ..sort((a, b) {
        final d = (b['date'] as String).compareTo(a['date'] as String);
        return d != 0 ? d : (a['voucher_number'] as String).compareTo(b['voucher_number'] as String);
      });
    return _applySearch(rows, (r) => '${r['voucher_number']} ${r['party']} ${r['product']} ${r['sku']}');
  }

  List<Map<String, dynamic>> _applySearch(List<Map<String, dynamic>> rows, String Function(Map<String, dynamic>) text) {
    if (_search.trim().isEmpty) return rows;
    final q = _search.toLowerCase();
    return rows.where((r) => text(r).toLowerCase().contains(q)).toList();
  }

  Future<void> _pickRange() async {
    final r = await showDateRangePicker(
      context: context, firstDate: DateTime(2020), lastDate: DateTime(2100),
      initialDateRange: DateTimeRange(start: _from, end: _to),
    );
    if (r != null) { setState(() { _from = r.start; _to = r.end; }); _load(); }
  }

  // PDF --------------------------------------------------------------------
  // DO numbers compare correctly when every digit run is zero-padded.
  String _doKey(String v) => v.toUpperCase().replaceAllMapped(RegExp(r'\d+'), (m) => m[0]!.padLeft(10, '0'));

  List<Map<String, dynamic>> _linesInRange(String from, String to) {
    final f = from.isEmpty ? null : _doKey(from);
    final t = to.isEmpty ? null : _doKey(to);
    return _lines.where((r) {
      final k = _doKey('${r['voucher_number']}');
      if (f != null && k.compareTo(f) < 0) return false;
      if (t != null && k.compareTo(t) > 0) return false;
      return true;
    }).toList();
  }

  Future<void> _printDialog() async {
    final dos = _lines.map((r) => '${r['voucher_number']}').where((v) => v.isNotEmpty).toSet().toList()
      ..sort((a, b) => _doKey(a).compareTo(_doKey(b)));
    String from = '', to = '';
    String? fromErr, toErr;
    String? match(String v) {
      for (final d in dos) { if (d.toLowerCase() == v.trim().toLowerCase()) return d; }
      return null;
    }
    Widget field(String label, String hint, void Function(String) set, String? err, void Function(void Function()) ss, {bool focus = false}) {
      return Autocomplete<String>(
        optionsBuilder: (v) {
          final q = v.text.trim().toLowerCase();
          final o = q.isEmpty ? dos : dos.where((d) => d.toLowerCase().contains(q));
          return o.take(60);
        },
        onSelected: (v) => ss(() { set(v); }),
        fieldViewBuilder: (ctx, ctrl, fn, onSubmit) => TextField(
          controller: ctrl, focusNode: fn, autofocus: focus,
          onChanged: (v) => ss(() { set(v.trim()); }),
          onSubmitted: (_) => onSubmit(),
          decoration: InputDecoration(labelText: label, hintText: hint, isDense: true, errorText: err,
              border: const OutlineInputBorder(), suffixIcon: const Icon(Icons.arrow_drop_down)),
        ),
      );
    }
    final res = await showDialog<List<String>>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, ss) {
        final fm = from.isEmpty ? '' : (match(from) ?? from);
        final tm = to.isEmpty ? '' : (match(to) ?? to);
        final inRange = (match(from) != null || from.isEmpty) && (match(to) != null || to.isEmpty) ? _linesInRange(fm, tm) : <Map<String, dynamic>>[];
        final doCount = inRange.map((r) => r['voucher_number']).toSet().length;
        final units = inRange.fold<double>(0, (s, r) => s + (r['qty'] as double));
        return AlertDialog(
          title: const Text('Print Dispatch Summary'),
          content: SizedBox(
            width: 440,
            child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${DateFormat('d MMM y').format(_from)} to ${DateFormat('d MMM y').format(_to)}  ·  ${_branch == 'all' ? 'All branches' : _branchName(_branch)}',
                  style: const TextStyle(fontSize: 12, color: Colors.black54)),
              const SizedBox(height: 14),
              const Text('Limit by Delivery Order (optional)', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
              const SizedBox(height: 8),
              if (MediaQuery.of(ctx).size.width < 600) ...[
                field('From DO', 'e.g. first DO', (v) => from = v, fromErr, ss),
                const SizedBox(height: 12),
                field('To DO (empty = onwards)', 'Leave empty', (v) => to = v, toErr, ss),
              ] else
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Expanded(child: field('From DO', 'e.g. first DO', (v) => from = v, fromErr, ss, focus: true)),
                  const SizedBox(width: 12),
                  Expanded(child: field('To DO (empty = onwards)', 'Leave empty', (v) => to = v, toErr, ss)),
                ]),
              const SizedBox(height: 6),
              const Text('Type to search a DO number, then pick it from the list.', style: TextStyle(fontSize: 11, color: Colors.black54)),
              if (_search.trim().isNotEmpty)
                const Padding(padding: EdgeInsets.only(top: 4), child: Text('The search box on the screen also applies to the print.', style: TextStyle(fontSize: 11, color: Colors.orange))),
              const SizedBox(height: 12),
              Container(
                width: double.infinity, padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(color: Colors.grey.shade100, borderRadius: BorderRadius.circular(8)),
                child: Text(
                  (from.isNotEmpty && match(from) == null) || (to.isNotEmpty && match(to) == null)
                      ? 'Pick a DO number from the list.'
                      : 'This print will include: $doCount DOs · ${inRange.length} lines · ${_qtyFmt.format(units)} units',
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
              ),
            ])),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            FilledButton(
              onPressed: () {
                final okF = from.isEmpty || match(from) != null;
                final okT = to.isEmpty || match(to) != null;
                if (!okF || !okT) {
                  ss(() { fromErr = okF ? null : 'Not found in this period'; toErr = okT ? null : 'Not found in this period'; });
                  return;
                }
                if (inRange.isEmpty) return;
                Navigator.pop(ctx, [from.isEmpty ? '' : match(from)!, to.isEmpty ? '' : match(to)!]);
              },
              child: const Text('Print'),
            ),
          ],
        );
      }),
    );
    if (res != null) {
      try {
        await _pdf(res[0], res[1]);
      } catch (e) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('Could not create the PDF', e))));
      }
    }
  }

  // Register print: one section per DO (header line + its items).
  List<pw.Widget> _registerSections(List<Map<String, dynamic>> rows, String Function(String) fmtDate) {
    final groups = <String, List<Map<String, dynamic>>>{};
    for (final r in rows) { groups.putIfAbsent('${r['voucher_number']}', () => []).add(r); }
    final out = <pw.Widget>[];
    for (final e in groups.entries) {
      final first = e.value.first;
      final tot = e.value.fold<double>(0, (s, r) => s + (r['qty'] as double));
      out.add(pw.Container(
        width: double.infinity,
        margin: const pw.EdgeInsets.only(top: 10),
        padding: const pw.EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        decoration: const pw.BoxDecoration(color: PdfColors.grey200, border: pw.Border(top: pw.BorderSide(width: 0.8), left: pw.BorderSide(width: 0.5), right: pw.BorderSide(width: 0.5))),
        child: pw.Row(children: [
          pw.Text(e.key, style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold)),
          pw.SizedBox(width: 12),
          pw.Text(fmtDate('${first['date']}'), style: const pw.TextStyle(fontSize: 9)),
          pw.SizedBox(width: 12),
          pw.Expanded(child: pw.Text('${first['party']}', style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold))),
          pw.Text('${e.value.length} item(s)  |  Qty ${_qtyFmt.format(tot)}', style: const pw.TextStyle(fontSize: 9)),
        ]),
      ));
      // Items table on the left; one empty signing box on the right, as tall as the table.
      // Long DOs are cut into chunks so a section can continue on the next page.
      const chunk = 24;
      for (var c = 0; c < e.value.length; c += chunk) {
        final part = e.value.sublist(c, (c + chunk) > e.value.length ? e.value.length : c + chunk);
        out.add(pw.Row(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
          pw.Expanded(child: pw.TableHelper.fromTextArray(
            headers: ['#', 'Product', 'Qty'],
            data: [
              for (var i = 0; i < part.length; i++)
                ['${c + i + 1}', '${part[i]['product']}${part[i]['foc'] == true ? ' (FOC)' : ''}', _qtyFmt.format(part[i]['qty'])],
            ],
            headerStyle: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
            cellStyle: const pw.TextStyle(fontSize: 9),
            headerDecoration: const pw.BoxDecoration(),
            cellAlignments: {0: pw.Alignment.centerLeft, 2: pw.Alignment.centerRight},
            columnWidths: {0: const pw.FlexColumnWidth(0.5), 1: const pw.FlexColumnWidth(6), 2: const pw.FlexColumnWidth(1.2)},
            cellHeight: 22,
          )),
          for (final who in const ['Warehouse incharge', 'Received by'])
            pw.Container(
              width: 95, height: 22.0 * (part.length + 1),
              alignment: pw.Alignment.topCenter,
              padding: const pw.EdgeInsets.only(top: 6),
              decoration: pw.BoxDecoration(border: pw.Border.all(width: 0.8)),
              child: pw.Text(who, style: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold)),
            ),
        ]));
      }
    }
    return out;
  }

  Future<void> _pdf(String doFrom, String doTo) async {
    final productMode = _view == 'product';
    final registerMode = _view == 'register';
    final hasRange = doFrom.isNotEmpty || doTo.isNotEmpty;
    _rangeLines = hasRange ? _linesInRange(doFrom, doTo) : null;
    final List<Map<String, dynamic>> rows;
    try {
      rows = registerMode ? _registerRows : (productMode ? _productRows : _customerRows);
    } finally {
      _rangeLines = null;
    }
    final rangeText = !hasRange ? '' : (doTo.isEmpty ? '     |     $doFrom onwards' : (doFrom.isEmpty ? '     |     up to $doTo' : '     |     $doFrom to $doTo'));
    final org = ref.read(currentUserProvider)?.orgName ?? '';
    final branchName = _branch == 'all' ? 'All branches' : (_branches.firstWhere((b) => b['id'] == _branch, orElse: () => {'name': _branch})['name'] as String);
    final doc = pw.Document();
    String fmtDate(String d) { final dt = DateTime.tryParse(d); return dt != null ? DateFormat('dd/MM/yyyy').format(dt) : d; }

    final headers = registerMode
        ? ['#', 'DO No', 'Date', 'Party', 'Product', 'Qty', 'Warehouse incharge', 'Received by']
        : productMode
            ? ['#', 'Product', 'SKU', 'UOM', 'Qty', 'FOC', 'Customers', 'Warehouse incharge', 'Received by']
            : ['#', 'Customer', 'Code', 'DOs', 'Products', 'Qty', 'FOC', 'Warehouse incharge', 'Received by'];
    final data = <List<String>>[];
    for (var i = 0; i < rows.length; i++) {
      final r = rows[i];
      if (registerMode) {
        data.add(['${i + 1}', '${r['voucher_number']}', fmtDate('${r['date']}'), '${r['party']}', '${r['product']}${r['foc'] == true ? ' (FOC)' : ''}', _qtyFmt.format(r['qty']), '', '']);
      } else if (productMode) {
        data.add(['${i + 1}', '${r['name']}', '${r['sku']}', '${r['uom']}', _qtyFmt.format(r['qty']), _qtyFmt.format(r['foc']), '${r['custs']}', '', '']);
      } else {
        data.add(['${i + 1}', '${r['name']}', '${r['code']}', '${r['dos']}', '${r['prods']}', _qtyFmt.format(r['qty']), _qtyFmt.format(r['foc']), '', '']);
      }
    }
    final totalQty = rows.fold<double>(0, (s, r) => s + (r['qty'] as double));
    final totalFoc = registerMode
        ? rows.fold<double>(0, (s, r) => s + ((r['foc'] == true) ? (r['qty'] as double) : 0))
        : rows.fold<double>(0, (s, r) => s + (r['foc'] as double));
    final totalRow = registerMode
        ? ['', 'Total', '', '', '', _qtyFmt.format(totalQty), '', '']
        : productMode
            ? ['', 'Total', '', '', _qtyFmt.format(totalQty), _qtyFmt.format(totalFoc), '', '', '']
            : ['', 'Total', '', '', '', _qtyFmt.format(totalQty), _qtyFmt.format(totalFoc), '', ''];

    final List<pw.Widget> tableWidgets = registerMode
        ? _registerSections(rows, fmtDate)
        : [
        pw.TableHelper.fromTextArray(
          headers: headers,
          data: [...data, totalRow],
          headerStyle: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold),
          cellStyle: const pw.TextStyle(fontSize: 9),
          headerDecoration: const pw.BoxDecoration(color: PdfColors.grey200),
          cellAlignments: registerMode
              ? {0: pw.Alignment.centerLeft, 5: pw.Alignment.centerRight}
              : productMode
                  ? {0: pw.Alignment.centerLeft, 4: pw.Alignment.centerRight, 5: pw.Alignment.centerRight, 6: pw.Alignment.centerRight}
                  : {0: pw.Alignment.centerLeft, 3: pw.Alignment.centerRight, 4: pw.Alignment.centerRight, 5: pw.Alignment.centerRight, 6: pw.Alignment.centerRight},
          rowDecoration: const pw.BoxDecoration(border: pw.Border(bottom: pw.BorderSide(color: PdfColors.grey300, width: 0.5))),
          // Fixed proportions for every column: with auto widths long names took the
          // whole page and squeezed the blank "Received by" column to nothing.
          columnWidths: {
            for (var i = 0; i < headers.length; i++)
              i: pw.FlexColumnWidth((registerMode
                  ? const [0.5, 1.7, 1.2, 3.0, 3.4, 1.0, 2.0, 2.0]
                  : productMode
                      ? const [0.5, 3.2, 1.6, 0.8, 1.0, 0.8, 1.1, 2.0, 2.0]
                      : const [0.5, 3.2, 1.3, 0.8, 1.1, 1.0, 0.8, 2.0, 2.0])[i]),
          },
          cellHeight: 22,
        )
          ];
    doc.addPage(pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      margin: const pw.EdgeInsets.all(28),
      build: (ctx) => [
        if (org.isNotEmpty) pw.Text(org, style: pw.TextStyle(fontSize: 11, color: PdfColors.grey700)),
        pw.Text('Dispatch Summary - ${registerMode ? 'Register' : (productMode ? 'Product-wise' : 'Customer-wise')}', style: pw.TextStyle(fontSize: 18, fontWeight: pw.FontWeight.bold)),
        pw.SizedBox(height: 2),
        pw.Text('${DateFormat('d MMM y').format(_from)} to ${DateFormat('d MMM y').format(_to)}     |     $branchName$rangeText     |     Based on Delivery Orders (dispatched qty)', style: pw.TextStyle(fontSize: 10, color: PdfColors.grey700)),
        pw.SizedBox(height: 12),
        ...tableWidgets,
        pw.SizedBox(height: 8),
        pw.Text('Total dispatched: ${_qtyFmt.format(totalQty)} (incl. FOC ${_qtyFmt.format(totalFoc)})', style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold)),
      ],
    ));
    await outputPdf(await doc.save(), 'Dispatch Summary', date: _to);
  }

  @override
  Widget build(BuildContext context) {
    final productMode = _view == 'product';
    final registerMode = _view == 'register';
    final rows = registerMode ? _registerRows : (productMode ? _productRows : _customerRows);
    final totalQty = rows.fold<double>(0, (s, r) => s + (r['qty'] as double));
    final totalFoc = registerMode
        ? rows.fold<double>(0, (s, r) => s + ((r['foc'] == true) ? (r['qty'] as double) : 0))
        : rows.fold<double>(0, (s, r) => s + (r['foc'] as double));

    final narrow = MediaQuery.of(context).size.width < 700;
    final fieldW = MediaQuery.of(context).size.width - 40;
    final viewLabel = registerMode ? 'Register' : (productMode ? 'Product-wise' : 'Customer-wise');
    return Container(
      color: AppTheme.background,
      child: Column(children: [
        // Header + controls
        Container(
          padding: EdgeInsets.fromLTRB(narrow ? 12 : 20, narrow ? 10 : 16, narrow ? 12 : 20, narrow ? 8 : 12),
          decoration: const BoxDecoration(color: Colors.white, border: Border(bottom: BorderSide(color: AppTheme.border))),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Icon(Icons.local_shipping_outlined, color: AppTheme.primary),
              const SizedBox(width: 10),
              const Text('Dispatch Summary', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
              const Spacer(),
              if (narrow)
                IconButton(
                  tooltip: _filtersOpen ? 'Hide filters' : 'Filters',
                  onPressed: () => setState(() => _filtersOpen = !_filtersOpen),
                  icon: Icon(_filtersOpen ? Icons.filter_alt_off_outlined : Icons.filter_alt_outlined, color: AppTheme.primary),
                ),
              if (narrow)
                IconButton.filledTonal(tooltip: 'PDF / Print', onPressed: rows.isEmpty ? null : _printDialog, icon: const Icon(Icons.picture_as_pdf_outlined, size: 20))
              else
                OutlinedButton.icon(onPressed: rows.isEmpty ? null : _printDialog, icon: const Icon(Icons.picture_as_pdf_outlined, size: 16), label: const Text('PDF / Print')),
            ]),
            if (narrow && !_filtersOpen)
              InkWell(
                onTap: () => setState(() => _filtersOpen = true),
                child: Padding(
                  padding: const EdgeInsets.only(top: 4, bottom: 2),
                  child: Text('${DateFormat('d MMM').format(_from)} – ${DateFormat('d MMM y').format(_to)}  ·  ${_branch == 'all' ? 'All branches' : _branchName(_branch)}  ·  $viewLabel${_search.trim().isEmpty ? '' : '  ·  "${_search.trim()}"'}',
                      style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                ),
              ),
            if (!narrow || _filtersOpen) const SizedBox(height: 12),
            if (!narrow || _filtersOpen) Wrap(spacing: 12, runSpacing: 10, crossAxisAlignment: WrapCrossAlignment.center, children: [
              OutlinedButton.icon(onPressed: _pickRange, icon: const Icon(Icons.event, size: 16), label: Text('${DateFormat('d MMM').format(_from)} – ${DateFormat('d MMM y').format(_to)}')),
              // View toggle
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Container(
                  decoration: BoxDecoration(border: Border.all(color: AppTheme.border), borderRadius: BorderRadius.circular(8)),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    _viewTab('customer', 'Customer-wise', Icons.store_outlined),
                    _viewTab('product', 'Product-wise', Icons.inventory_2_outlined),
                    _viewTab('register', 'Register (lines)', Icons.list_alt_outlined),
                  ]),
                ),
              ),
              // Branch
              SizedBox(width: narrow ? fieldW : 200, child: DropdownButtonFormField<String>(
                value: _branch,
                isDense: true,
                decoration: const InputDecoration(labelText: 'Branch', isDense: true, border: OutlineInputBorder(), contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8)),
                items: [
                  const DropdownMenuItem(value: 'all', child: Text('All branches', style: TextStyle(fontSize: 13))),
                  ..._branches.map((b) => DropdownMenuItem(value: b['id'] as String, child: Text(b['name'] as String? ?? '-', style: const TextStyle(fontSize: 13), overflow: TextOverflow.ellipsis))),
                ],
                onChanged: (v) { setState(() => _branch = v ?? 'all'); _load(); },
              )),
              SizedBox(width: narrow ? fieldW : 220, child: TextField(
                decoration: InputDecoration(hintText: registerMode ? 'Search DO / party / product...' : (productMode ? 'Search product...' : 'Search customer...'), prefixIcon: const Icon(Icons.search, size: 18), isDense: true, border: const OutlineInputBorder()),
                onChanged: (v) => setState(() => _search = v),
              )),
            ]),
          ]),
        ),
        // Totals strip
        if (!_loading)
          Container(
            width: double.infinity,
            color: AppTheme.primary.withOpacity(0.05),
            padding: EdgeInsets.symmetric(horizontal: narrow ? 12 : 20, vertical: narrow ? 5 : 8),
            child: Text(
              '${rows.length} ${registerMode ? 'line(s)' : (productMode ? 'product(s)' : 'customer(s)')}   ·   Total dispatched ${_qtyFmt.format(totalQty)} units   ·   FOC ${_qtyFmt.format(totalFoc)}',
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: AppTheme.primary),
            ),
          ),
        Expanded(
          child: _loading
              ? const Center(child: BrandSpinner())
              : rows.isEmpty
                  ? const Center(child: Text('No dispatches in this period.', style: TextStyle(color: AppTheme.textSecondary)))
                  : registerMode ? _registerTable(rows) : (productMode ? _productTable(rows) : _customerTable(rows)),
        ),
      ]),
    );
  }

  Widget _viewTab(String value, String label, IconData ic) {
    final active = _view == value;
    return GestureDetector(
      onTap: () => setState(() => _view = value),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        decoration: BoxDecoration(color: active ? AppTheme.primary : Colors.transparent, borderRadius: BorderRadius.circular(6)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(ic, size: 15, color: active ? Colors.white : AppTheme.textSecondary),
          const SizedBox(width: 6),
          Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: active ? Colors.white : AppTheme.textSecondary)),
        ]),
      ),
    );
  }

  Widget _customerTable(List<Map<String, dynamic>> rows) {
    return HScrollOnNarrow(minWidth: 640, child: ListView(padding: const EdgeInsets.all(16), children: [
      _tableHeader(const ['Customer', 'DOs', 'Products', 'Qty', 'FOC'], const [4, 1, 1, 2, 1], right: const {1, 2, 3, 4}),
      ...rows.map((r) => _row([
            _cell('${r['name']}', flex: 4, sub: '${r['code']}'),
            _cell('${r['dos']}', flex: 1, right: true),
            _cell('${r['prods']}', flex: 1, right: true),
            _cell(_qtyFmt.format(r['qty']), flex: 2, right: true, bold: true),
            _cell(_qtyFmt.format(r['foc']), flex: 1, right: true),
          ])),
    ]));
  }

  Widget _productTable(List<Map<String, dynamic>> rows) {
    return HScrollOnNarrow(minWidth: 680, child: ListView(padding: const EdgeInsets.all(16), children: [
      _tableHeader(const ['Product', 'SKU', 'UOM', 'Qty', 'FOC', 'Cust.'], const [5, 2, 1, 2, 1, 1], right: const {3, 4, 5}),
      ...rows.map((r) => _row([
            _cell('${r['name']}', flex: 5),
            _cell('${r['sku']}', flex: 2),
            _cell('${r['uom']}', flex: 1),
            _cell(_qtyFmt.format(r['qty']), flex: 2, right: true, bold: true),
            _cell(_qtyFmt.format(r['foc']), flex: 1, right: true),
            _cell('${r['custs']}', flex: 1, right: true),
          ])),
    ]));
  }

  Widget _registerTable(List<Map<String, dynamic>> rows) {
    String fmtDate(String d) {
      final dt = DateTime.tryParse(d);
      return dt != null ? DateFormat('dd/MM/yyyy').format(dt) : d;
    }
    return HScrollOnNarrow(minWidth: 900, child: ListView(padding: const EdgeInsets.all(16), children: [
      _tableHeader(const ['DO No', 'Date', 'Party', 'Product', 'SKU', 'Qty', 'Branch'], const [2, 2, 4, 5, 2, 2, 2], right: const {5}),
      ...rows.map((r) => _row([
            _cell('${r['voucher_number']}', flex: 2, bold: true),
            _cell(fmtDate('${r['date']}'), flex: 2),
            _cell('${r['party']}', flex: 4),
            _cell('${r['product']}${r['foc'] == true ? '  (FOC)' : ''}', flex: 5),
            _cell('${r['sku']}', flex: 2),
            _cell(_qtyFmt.format(r['qty']), flex: 2, right: true, bold: true),
            _cell('${r['branch']}', flex: 2),
          ])),
    ]));
  }

  Widget _tableHeader(List<String> labels, List<int> flexes, {Set<int> right = const {}}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(color: AppTheme.background, borderRadius: BorderRadius.circular(6)),
      child: Row(children: [
        for (var i = 0; i < labels.length; i++)
          Expanded(flex: flexes[i], child: Padding(padding: EdgeInsets.only(right: right.contains(i) ? 16 : 0), child: Text(labels[i], textAlign: right.contains(i) ? TextAlign.right : TextAlign.left, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)))),
      ]),
    );
  }

  Widget _row(List<Widget> cells) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border, width: 0.5))),
        child: Row(children: cells),
      );

  Widget _cell(String text, {int flex = 1, bool right = false, bool bold = false, String? sub}) {
    return Expanded(
      flex: flex,
      child: Padding(
        padding: EdgeInsets.only(right: right ? 16 : 0),
        child: Column(crossAxisAlignment: right ? CrossAxisAlignment.end : CrossAxisAlignment.start, children: [
          Text(text, style: TextStyle(fontSize: 13, fontWeight: bold ? FontWeight.w700 : FontWeight.w400)),
          if (sub != null && sub.isNotEmpty) Text(sub, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
        ]),
      ),
    );
  }
}
