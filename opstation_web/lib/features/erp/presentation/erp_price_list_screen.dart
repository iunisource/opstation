import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:excel/excel.dart' as xls;

import '../../../core/theme/app_theme.dart';
import '../../auth/auth_controller.dart';
import '../../../core/layout/main_layout.dart' show selectedBranchProvider;

import 'package:opstation_web/core/pdf/pdf_output.dart';

import '../../../core/format/time_format.dart';
import '../services/voucher_prefix.dart';

/// Price List Generator — pick Main Group / Group / Sub Group (each All or a
/// multi-select), a margin %, and a cost source (Purchase = cost price,
/// Selling = selling price, BoM = bill-of-materials roll-up). Rate = base ×
/// (1 + margin). Output: Sr# / SKU / Product / UOM / Rate as an on-screen
/// preview and a PDF (print or save).
class ErpPriceListScreen extends ConsumerStatefulWidget {
  const ErpPriceListScreen({super.key});
  @override
  ConsumerState<ErpPriceListScreen> createState() => _ErpPriceListScreenState();
}

class _P {
  final String id, sku, name, main, group, sub, uom;
  final double cost, sell;
  _P(
    this.id,
    this.sku,
    this.name,
    this.main,
    this.group,
    this.sub,
    this.uom,
    this.cost,
    this.sell,
  );
}

/// One printed line — from the live generator or from a saved snapshot.
class _Line {
  final String productId, sku, name, uom;
  final double rate;
  final bool edited;
  // Cost the rate was based on, and the formula rate, at the time (saved
  // lists keep these from SQL 343 on, so the "Quoted = X%" line still works).
  final double? base, calc;
  // Product's own formula (source / method / %) when it differs from the list's.
  final Map<String, dynamic>? fx;
  const _Line(
    this.productId,
    this.sku,
    this.name,
    this.uom,
    this.rate,
    this.edited, {
    this.base,
    this.calc,
    this.fx,
  });
}

/// A product's own pricing formula (overrides the list's source / method / %).
class _Fx {
  final String source, method;
  final double margin;
  const _Fx(this.source, this.method, this.margin);
  Map<String, dynamic> toJson() => {
        'source': source,
        'method': method,
        'margin': margin,
      };
  static _Fx? fromJson(dynamic j) => j is Map
      ? _Fx(
          '${j['source'] ?? 'purchase'}',
          '${j['method'] ?? 'markup'}',
          (j['margin'] as num?)?.toDouble() ?? 0,
        )
      : null;
}

String _srcLabel(String s) => s == 'selling'
    ? 'Selling Price'
    : (s == 'bom' ? 'BoM Cost' : 'Purchase Cost');
String _methLabel(String m) =>
    m == 'margin' ? 'margin on price' : 'markup on cost';

class _ErpPriceListScreenState extends ConsumerState<ErpPriceListScreen> {
  bool _loading = true;
  String? _error;
  List<_P> _products = [];
  final Map<String, double> _bomRate = {}; // product_id -> BOM roll-up per unit
  bool _bomLoaded = false;

  final Set<String> _mains = {};
  final Set<String> _groups = {};
  final Set<String> _subs = {};
  final _searchCtrl =
      TextEditingController(); // brand / keyword filter (name or SKU)
  final Set<String> _excluded =
      {}; // lines taken off the live list with the delete button
  final Set<String> _pickedIds =
      {}; // explicit product picks (overrides the filtered set)
  final _marginCtrl =
      TextEditingController(); // user-entered; 15 shown only as a hint
  // Remarks / terms printed at the end of the PDF & Excel — only when filled.
  final _remarksCtrl = TextEditingController();
  String _source = 'purchase'; // purchase | selling | bom
  String _method = 'markup'; // markup (× (1+m)) | margin (÷ (1−m))
  String _title = 'Price List'; // printed heading: 'Price List' | 'Cost Sheet'
  final Map<String, double> _override =
      {}; // product_id -> manually entered rate
  final Map<String, _Fx> _pf = {}; // product_id -> its own formula
  Map<String, dynamic>?
      _snap; // a saved price list being viewed (read-only); null = live generator
  // A saved list reopened in the generator for editing: {id, name, notes, title, created_by}.
  Map<String, dynamic>? _editing;
  final _qty = NumberFormat('#,##0.##');

  @override
  void initState() {
    super.initState();
    _searchCtrl.addListener(() => setState(() {}));
    _load();
  }

  @override
  void dispose() {
    _marginCtrl.dispose();
    _remarksCtrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  String? get _orgId => ref.read(currentUserProvider)?.orgId;

  Future<void> _load() async {
    final orgId = _orgId;
    if (orgId == null) {
      setState(() => _loading = false);
      return;
    }
    try {
      final c = Supabase.instance.client;
      final uoms =
          await c.from('uoms').select('id, abbreviation').eq('org_id', orgId);
      final uomMap = {
        for (final u in uoms as List)
          u['id'] as String: (u['abbreviation'] as String? ?? ''),
      };
      final rows = <_P>[];
      for (int from = 0;; from += 1000) {
        final page = List<Map<String, dynamic>>.from(
          await c
              .from('products')
              .select(
                'id, sku, name, product_main_group, product_group, product_sub_group, cost_price, selling_price, base_uom_id, is_active',
              )
              .eq('org_id', orgId)
              .eq('is_active', true)
              .order('name')
              .range(from, from + 999),
        );
        for (final p in page) {
          rows.add(
            _P(
              p['id'] as String,
              (p['sku'] as String?) ?? '',
              (p['name'] as String?) ?? '(unnamed)',
              (p['product_main_group'] as String?)?.trim() ?? '',
              (p['product_group'] as String?)?.trim() ?? '',
              (p['product_sub_group'] as String?)?.trim() ?? '',
              uomMap[p['base_uom_id']] ?? '',
              (p['cost_price'] as num?)?.toDouble() ?? 0,
              (p['selling_price'] as num?)?.toDouble() ?? 0,
            ),
          );
        }
        if (page.length < 1000 || from > 500000) break;
      }
      if (!mounted) return;
      setState(() {
        _products = rows;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString().split('\n').first;
        _loading = false;
      });
    }
  }

  Future<void> _ensureBomRates() async {
    if (_bomLoaded) return;
    final orgId = _orgId;
    if (orgId == null) return;
    final c = Supabase.instance.client;
    // Every query is paged / chunked: the database returns at most 1000 rows
    // per call, so with many BOMs the components list was cut off and most
    // recipes were costed with missing parts (or fell back to purchase cost).
    Future<List<Map<String, dynamic>>> pageAll(
      dynamic Function(int from, int to) q,
    ) async {
      final out = <Map<String, dynamic>>[];
      for (int from = 0;; from += 1000) {
        final page = List<Map<String, dynamic>>.from(await q(from, from + 999));
        out.addAll(page);
        if (page.length < 1000 || from > 500000) break;
      }
      return out;
    }

    final headers = await pageAll(
      (f, t) => c
          .from('bom_headers')
          .select('id, product_id, output_qty')
          .eq('org_id', orgId)
          .eq('status', 'active')
          .order('id')
          .range(f, t),
    );
    final bomIds = headers.map((h) => h['id'] as String).toList();
    final comps = <Map<String, dynamic>>[];
    final ohs = <Map<String, dynamic>>[];
    for (var i = 0; i < bomIds.length; i += 100) {
      final chunk = bomIds.sublist(
        i,
        i + 100 > bomIds.length ? bomIds.length : i + 100,
      );
      comps.addAll(
        await pageAll(
          (f, t) => c
              .from('bom_components')
              .select('bom_id, product_id, quantity')
              .inFilter('bom_id', chunk)
              .order('id')
              .range(f, t),
        ),
      );
      ohs.addAll(
        await pageAll(
          (f, t) => c
              .from('bom_overheads')
              .select('bom_id, amount')
              .inFilter('bom_id', chunk)
              .order('id')
              .range(f, t),
        ),
      );
    }
    // Component costs: from the product list, plus any component that isn't in
    // it (e.g. an inactive raw material) fetched directly.
    final costById = {for (final p in _products) p.id: p.cost};
    final missing = {for (final r in comps) '${r['product_id']}'}
      ..removeWhere(costById.containsKey);
    final miss = missing.toList();
    for (var i = 0; i < miss.length; i += 100) {
      final chunk = miss.sublist(
        i,
        i + 100 > miss.length ? miss.length : i + 100,
      );
      final rows = await c
          .from('products')
          .select('id, cost_price')
          .inFilter('id', chunk);
      for (final r in rows as List) {
        costById['${r['id']}'] = (r['cost_price'] as num?)?.toDouble() ?? 0;
      }
    }
    final compByBom = <String, double>{};
    for (final r in comps) {
      final bid = r['bom_id'] as String;
      final qty = (r['quantity'] as num?)?.toDouble() ?? 0;
      final cc = costById['${r['product_id']}'] ?? 0;
      compByBom[bid] = (compByBom[bid] ?? 0) + qty * cc;
    }
    final ohByBom = <String, double>{};
    for (final r in ohs) {
      final bid = r['bom_id'] as String;
      ohByBom[bid] =
          (ohByBom[bid] ?? 0) + ((r['amount'] as num?)?.toDouble() ?? 0);
    }
    _bomRate.clear();
    for (final h in headers) {
      final out = (h['output_qty'] as num?)?.toDouble() ?? 1;
      if (out <= 0) continue;
      final total = (compByBom[h['id']] ?? 0) + (ohByBom[h['id']] ?? 0);
      _bomRate[h['product_id'] as String] = total / out;
    }
    _bomLoaded = true;
  }

  // ── options that cascade with the higher-level selection ──────────────────
  List<String> get _mainOptions =>
      (_products.map((p) => p.main).where((s) => s.isNotEmpty).toSet().toList()
        ..sort());
  List<String> get _groupOptions => (_products
      .where((p) => _mains.isEmpty || _mains.contains(p.main))
      .map((p) => p.group)
      .where((s) => s.isNotEmpty)
      .toSet()
      .toList()
    ..sort());
  List<String> get _subOptions => (_products
      .where(
        (p) =>
            (_mains.isEmpty || _mains.contains(p.main)) &&
            (_groups.isEmpty || _groups.contains(p.group)),
      )
      .map((p) => p.sub)
      .where((s) => s.isNotEmpty)
      .toSet()
      .toList()
    ..sort());

  int _cmp(_P a, _P b) {
    final m = a.main.compareTo(b.main);
    if (m != 0) return m;
    final g = a.group.compareTo(b.group);
    if (g != 0) return g;
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  }

  bool _matchGroups(_P p) {
    if (_mains.isNotEmpty && !_mains.contains(p.main)) return false;
    if (_groups.isNotEmpty && !_groups.contains(p.group)) return false;
    if (_subs.isNotEmpty && !_subs.contains(p.sub)) return false;
    return true;
  }

  // Split a search into words; a product matches when EVERY word appears
  // somewhere in its name or SKU (order/adjacency don't matter).
  List<String> _terms(String s) => s
      .trim()
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((t) => t.isNotEmpty)
      .toList();
  bool _matchTerms(_P p, List<String> terms) {
    if (terms.isEmpty) return true;
    final hay = '${p.name} ${p.sku}'.toLowerCase();
    return terms.every(hay.contains);
  }

  // Products matching the group filters + the brand/keyword search.
  List<_P> get _candidates {
    final terms = _terms(_searchCtrl.text);
    return _products
        .where((p) => _matchGroups(p) && _matchTerms(p, terms))
        .toList()
      ..sort(_cmp);
  }

  // The final list: an explicit pick if the user made one, else all candidates.
  List<_P> get _rows {
    final all = _pickedIds.isEmpty
        ? _candidates
        : (_products.where((p) => _pickedIds.contains(p.id)).toList()
          ..sort(_cmp));
    return _excluded.isEmpty
        ? all
        : all.where((p) => !_excluded.contains(p.id)).toList();
  }

  double get _margin => (double.tryParse(_marginCtrl.text.trim()) ?? 0);

  _Fx _fxOf(_P p) => _pf[p.id] ?? _Fx(_source, _method, _margin);

  double _base(_P p, [String? source]) {
    switch (source ?? _fxOf(p).source) {
      case 'selling':
        return p.sell;
      case 'bom':
        return _bomRate[p.id] ?? p.cost; // fallback to purchase cost
      default:
        return p.cost;
    }
  }

  /// Rate printed / exported: a manual override if one was entered, else the
  /// calculated rate.
  double _rate(_P p) => _override[p.id] ?? _calcRate(p);

  double _calcRate(_P p) => _calcWith(p, _fxOf(p));

  double _calcWith(_P p, _Fx fx) {
    final b = _base(p, fx.source);
    final m = fx.margin / 100;
    if (fx.method == 'margin') {
      // Margin on price: margin is a % OF the final price. Guard m>=100%.
      return m >= 1 ? b : b / (1 - m);
    }
    return b * (1 + m); // markup on cost
  }

  /// For a manually quoted rate: what % it works out to on the same cost
  /// source and method as the formula, and how far it is from the formula.
  /// e.g. "Quoted 160 = 45.5% markup on Purchase Cost 110 · formula 40% → 154 (+6, +3.9%)"
  String _quoteBasis(_P p, double rate) {
    final fx = _fxOf(p);
    return _basisText(
      rate: rate,
      base: _base(p),
      calc: _calcRate(p),
      margin: fx.margin,
      method: fx.method,
      methodLabel: _methLabel(fx.method),
      sourceLabel: _srcLabel(fx.source),
    );
  }

  String _fxNote(Map<String, dynamic> fx, double rate) {
    final f = _Fx.fromJson(fx)!;
    return 'Own formula: ${_srcLabel(f.source)}, ${_qty.format(f.margin)}% ${_methLabel(f.method)} → ${_qty.format(rate)}';
  }

  /// Same line for a saved list, from the cost / formula rate stored with it.
  String? _savedBasis(_Line l, Map<String, dynamic> snap) {
    if (l.base == null || l.calc == null) return null;
    final st = Map<String, dynamic>.from(snap['settings'] as Map? ?? {});
    final method = (st['method'] as String?) ?? 'markup';
    return _basisText(
      rate: l.rate,
      base: l.base!,
      calc: l.calc!,
      margin: (st['margin'] as num?)?.toDouble() ?? 0,
      method: method,
      methodLabel: (st['method_label'] as String?) ??
          (method == 'margin' ? 'margin on price' : 'markup on cost'),
      sourceLabel: (st['source_label'] as String?) ?? 'Cost',
    );
  }

  String _basisText({
    required double rate,
    required double base,
    required double calc,
    required double margin,
    required String method,
    required String methodLabel,
    required String sourceLabel,
  }) {
    final diff = rate - calc;
    final diffPct = calc > 0 ? diff / calc * 100 : 0.0;
    final sign = diff >= 0 ? '+' : '−';
    final vs = 'formula ${_qty.format(margin)}% → ${_qty.format(calc)} '
        '($sign${_qty.format(diff.abs())}, $sign${diffPct.abs().toStringAsFixed(1)}%)';
    if (base <= 0)
      return 'Quoted ${_qty.format(rate)} · no $sourceLabel to compare · $vs';
    final pct = method == 'margin'
        ? (rate > 0 ? (rate - base) / rate * 100 : 0.0)
        : (rate / base - 1) * 100;
    return 'Quoted ${_qty.format(rate)} = ${pct.toStringAsFixed(1)}% $methodLabel '
        '($sourceLabel ${_qty.format(base)}) · $vs';
  }

  /// Per product: use the list's formula, its own formula (source, method,
  /// %), or a fixed (manually forced) rate.
  Future<void> _editRate(_P p) async {
    final listFx = _Fx(_source, _method, _margin);
    final listCalc = _calcWith(p, listFx);
    String mode = _override.containsKey(p.id)
        ? 'fixed'
        : (_pf.containsKey(p.id) ? 'own' : 'list');
    var own = _pf[p.id] ?? listFx;
    final pctCtrl = TextEditingController(
      text: _qty.format(own.margin).replaceAll(',', ''),
    );
    final rateCtrl = TextEditingController(text: _rate(p).toStringAsFixed(2));
    rateCtrl.selection = TextSelection(
      baseOffset: 0,
      extentOffset: rateCtrl.text.length,
    );
    InputDecoration dec(String l) => InputDecoration(
          labelText: l,
          isDense: true,
          border: const OutlineInputBorder(),
        );
    final res = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) {
          final ownCalc = _calcWith(p, own);
          final fixed = double.tryParse(
            rateCtrl.text.trim().replaceAll(',', ''),
          );
          final noBom =
              own.source == 'bom' && _bomLoaded && !_bomRate.containsKey(p.id);
          Widget opt(String v, String title, String sub) => InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => setD(() => mode = v),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        mode == v
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                        size: 20,
                        color: mode == v
                            ? AppTheme.primary
                            : AppTheme.textSecondary,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              title,
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Text(
                              sub,
                              style: const TextStyle(
                                fontSize: 11.5,
                                color: AppTheme.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              );
          return AlertDialog(
            title: Text(
              p.name,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
            content: SizedBox(
              width: 460,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    opt(
                      'list',
                      'List formula',
                      '${_qty.format(listCalc)}  ·  $_sourceLabel, ${_qty.format(_margin)}% $_methodLabel',
                    ),
                    opt(
                      'own',
                      'Own formula for this product',
                      mode == 'own'
                          ? 'Rate ${_qty.format(ownCalc)}'
                          : 'Pick its own cost source, method and %',
                    ),
                    if (mode == 'own')
                      Padding(
                        padding: const EdgeInsets.fromLTRB(8, 4, 0, 8),
                        child: Column(
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: DropdownButtonFormField<String>(
                                    value: own.source,
                                    isExpanded: true,
                                    decoration: dec('Source of cost'),
                                    items: const [
                                      DropdownMenuItem(
                                        value: 'purchase',
                                        child: Text('Purchase (cost price)'),
                                      ),
                                      DropdownMenuItem(
                                        value: 'selling',
                                        child: Text('Selling price'),
                                      ),
                                      DropdownMenuItem(
                                        value: 'bom',
                                        child: Text('BoM cost'),
                                      ),
                                    ],
                                    onChanged: (v) async {
                                      own = _Fx(
                                        v ?? 'purchase',
                                        own.method,
                                        own.margin,
                                      );
                                      if (own.source == 'bom')
                                        await _ensureBomRates();
                                      setD(() {});
                                    },
                                  ),
                                ),
                                const SizedBox(width: 8),
                                SizedBox(
                                  width: 90,
                                  child: TextField(
                                    controller: pctCtrl,
                                    decoration: dec('%'),
                                    keyboardType:
                                        const TextInputType.numberWithOptions(
                                      decimal: true,
                                    ),
                                    onChanged: (v) => setD(
                                      () => own = _Fx(
                                        own.source,
                                        own.method,
                                        double.tryParse(v.trim()) ?? 0,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            DropdownButtonFormField<String>(
                              value: own.method,
                              isExpanded: true,
                              decoration: dec('Costing method'),
                              items: const [
                                DropdownMenuItem(
                                  value: 'markup',
                                  child: Text('Markup on cost'),
                                ),
                                DropdownMenuItem(
                                  value: 'margin',
                                  child: Text('Margin on price'),
                                ),
                              ],
                              onChanged: (v) => setD(
                                () => own = _Fx(
                                  own.source,
                                  v ?? 'markup',
                                  own.margin,
                                ),
                              ),
                            ),
                            const SizedBox(height: 6),
                            Align(
                              alignment: Alignment.centerLeft,
                              child: Text(
                                noBom
                                    ? 'No active BoM for this product — its purchase cost is used.'
                                    : '${_srcLabel(own.source)} ${_qty.format(_base(p, own.source))} → rate ${_qty.format(ownCalc)}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: noBom
                                      ? const Color(0xFFB91C1C)
                                      : AppTheme.textSecondary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    opt('fixed', 'Fixed rate', 'Type the price yourself'),
                    if (mode == 'fixed')
                      Padding(
                        padding: const EdgeInsets.fromLTRB(8, 4, 0, 4),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            TextField(
                              controller: rateCtrl,
                              autofocus: true,
                              decoration: dec('Rate'),
                              keyboardType:
                                  const TextInputType.numberWithOptions(
                                decimal: true,
                              ),
                              onChanged: (_) => setD(() {}),
                              onSubmitted: (_) => Navigator.pop(ctx, 'save'),
                            ),
                            const SizedBox(height: 6),
                            if (fixed != null)
                              Text(
                                _basisText(
                                  rate: fixed,
                                  base: _base(p, listFx.source),
                                  calc: listCalc,
                                  margin: _margin,
                                  method: _method,
                                  methodLabel: _methodLabel,
                                  sourceLabel: _sourceLabel,
                                ),
                                style: const TextStyle(
                                  fontSize: 11.5,
                                  color: Color(0xFF92400E),
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel'),
              ),
              ElevatedButton(
                onPressed: () => Navigator.pop(ctx, 'save'),
                child: const Text('Save'),
              ),
            ],
          );
        },
      ),
    );
    if (!mounted || res != 'save') return;
    setState(() {
      if (mode == 'list') {
        _override.remove(p.id);
        _pf.remove(p.id);
      } else if (mode == 'own') {
        _override.remove(p.id);
        final same = own.source == listFx.source &&
            own.method == listFx.method &&
            (own.margin - listFx.margin).abs() < 0.0001;
        if (same) {
          _pf.remove(p.id);
        } else {
          _pf[p.id] = own;
        }
      } else {
        final v = double.tryParse(rateCtrl.text.trim().replaceAll(',', ''));
        if (v == null || v < 0) return;
        _pf.remove(p.id);
        if ((v - listCalc).abs() < 0.005) {
          _override.remove(p.id);
        } else {
          _override[p.id] = v;
        }
      }
    });
  }

  String get _sourceLabel => _source == 'selling'
      ? 'Selling Price'
      : (_source == 'bom' ? 'BoM Cost' : 'Purchase Cost');

  String get _methodLabel =>
      _method == 'margin' ? 'margin on price' : 'markup on cost';

  Future<void> _pick(
    String title,
    List<String> options,
    Set<String> sel,
  ) async {
    final temp = Set<String>.from(sel);
    final searchCtrl = TextEditingController();
    final res = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) {
          final q = searchCtrl.text.trim().toLowerCase();
          final list = q.isEmpty
              ? options
              : options.where((o) => o.toLowerCase().contains(q)).toList();
          return AlertDialog(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
            title: Text(
              title,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            content: SizedBox(
              width: 400,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      TextButton(
                        onPressed: () => setD(
                          () => temp
                            ..clear()
                            ..addAll(list),
                        ),
                        child: const Text('Select all'),
                      ),
                      TextButton(
                        onPressed: () => setD(() => temp.clear()),
                        child: const Text('Clear'),
                      ),
                    ],
                  ),
                  TextField(
                    controller: searchCtrl,
                    autofocus: true,
                    decoration: const InputDecoration(
                      hintText: 'Search…',
                      isDense: true,
                      prefixIcon: Icon(Icons.search, size: 18),
                      border: OutlineInputBorder(),
                    ),
                    onChanged: (_) => setD(() {}),
                  ),
                  const SizedBox(height: 8),
                  Flexible(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 340),
                      child: ListView(
                        shrinkWrap: true,
                        children: [
                          for (final o in list)
                            CheckboxListTile(
                              dense: true,
                              controlAffinity: ListTileControlAffinity.leading,
                              title: Text(
                                o,
                                style: const TextStyle(fontSize: 13.5),
                              ),
                              value: temp.contains(o),
                              onChanged: (v) => setD(() {
                                if (v == true) {
                                  temp.add(o);
                                } else {
                                  temp.remove(o);
                                }
                              }),
                            ),
                          if (list.isEmpty)
                            const Padding(
                              padding: EdgeInsets.all(20),
                              child: Text(
                                'No options',
                                textAlign: TextAlign.center,
                                style: TextStyle(color: Colors.grey),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text('Apply (${temp.length})'),
              ),
            ],
          );
        },
      ),
    );
    if (res == true) {
      setState(() {
        sel
          ..clear()
          ..addAll(temp);
        // clear lower levels that no longer belong
        _groups.removeWhere((g) => !_groupOptions.contains(g));
        _subs.removeWhere((s) => !_subOptions.contains(s));
      });
    }
  }

  // Expandable popup product picker — search the whole catalogue (by brand,
  // product name or SKU) and tick the exact items to include. This is how you
  // bifurcate at brand level, e.g. "Alfa" + "Honda" air filters.
  Future<void> _pickProducts() async {
    final temp = Set<String>.from(_pickedIds);
    final expanded = <String>{}; // products whose full name is showing
    final searchCtrl = TextEditingController(text: _searchCtrl.text.trim());
    final res = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) {
          final terms = _terms(searchCtrl.text);
          final matches = (terms.isEmpty
                  ? _products.where((p) => temp.contains(p.id))
                  : _products.where((p) => _matchTerms(p, terms)))
              .toList()
            ..sort(_cmp);
          final shown = matches.take(400).toList();
          return AlertDialog(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
            title: const Text(
              'Choose products',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            content: SizedBox(
              width: 520,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: searchCtrl,
                    autofocus: true,
                    decoration: const InputDecoration(
                      hintText: 'Search brand / product / SKU…',
                      isDense: true,
                      prefixIcon: Icon(Icons.search, size: 18),
                      border: OutlineInputBorder(),
                    ),
                    onChanged: (_) => setD(() {}),
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Text(
                        '${temp.length} selected',
                        style: const TextStyle(
                          fontSize: 12,
                          color: AppTheme.textSecondary,
                        ),
                      ),
                      const Spacer(),
                      if (terms.isNotEmpty)
                        TextButton(
                          onPressed: () =>
                              setD(() => temp.addAll(shown.map((p) => p.id))),
                          child: Text('Add all ${shown.length}'),
                        ),
                      TextButton(
                        onPressed: () => setD(() => temp.clear()),
                        child: const Text('Clear'),
                      ),
                    ],
                  ),
                  Flexible(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 380),
                      child: shown.isEmpty
                          ? Center(
                              child: Padding(
                                padding: const EdgeInsets.all(24),
                                child: Text(
                                  terms.isEmpty
                                      ? 'Type a brand or product to search…'
                                      : 'No matches.',
                                  style: const TextStyle(
                                    color: AppTheme.textSecondary,
                                  ),
                                ),
                              ),
                            )
                          : ListView.builder(
                              shrinkWrap: true,
                              itemCount: shown.length,
                              itemBuilder: (_, i) {
                                final p = shown[i];
                                final open = expanded.contains(p.id);
                                return Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Checkbox(
                                      value: temp.contains(p.id),
                                      visualDensity: VisualDensity.compact,
                                      onChanged: (v) => setD(() {
                                        if (v == true) {
                                          temp.add(p.id);
                                        } else {
                                          temp.remove(p.id);
                                        }
                                      }),
                                    ),
                                    // Tap the name to read all of it (or fold it back up).
                                    Expanded(
                                      child: InkWell(
                                        onTap: () => setD(() {
                                          if (open) {
                                            expanded.remove(p.id);
                                          } else {
                                            expanded.add(p.id);
                                          }
                                        }),
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                            vertical: 7,
                                          ),
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Row(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                children: [
                                                  Expanded(
                                                    child: Text(
                                                      p.name,
                                                      style: const TextStyle(
                                                        fontSize: 13,
                                                      ),
                                                      maxLines: open ? null : 1,
                                                      overflow: open
                                                          ? TextOverflow.visible
                                                          : TextOverflow
                                                              .ellipsis,
                                                    ),
                                                  ),
                                                  if (p.name.length > 40)
                                                    Icon(
                                                      open
                                                          ? Icons.expand_less
                                                          : Icons.expand_more,
                                                      size: 16,
                                                      color: AppTheme
                                                          .textSecondary,
                                                    ),
                                                ],
                                              ),
                                              Text(
                                                [p.sku, p.main, p.group]
                                                    .where((s) => s.isNotEmpty)
                                                    .join('  ·  '),
                                                style: const TextStyle(
                                                  fontSize: 11,
                                                  color: AppTheme.textSecondary,
                                                ),
                                                maxLines: open ? null : 1,
                                                overflow: open
                                                    ? TextOverflow.visible
                                                    : TextOverflow.ellipsis,
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                );
                              },
                            ),
                    ),
                  ),
                  if (matches.length > shown.length)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        'Showing first ${shown.length} of ${matches.length} — refine the search to see the rest.',
                        style: const TextStyle(
                          fontSize: 11,
                          color: AppTheme.textSecondary,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text('Use ${temp.length} product(s)'),
              ),
            ],
          );
        },
      ),
    );
    if (res == true)
      setState(() {
        _pickedIds
          ..clear()
          ..addAll(temp);
        _excluded.removeAll(temp);
      });
  }

  Widget _filterChip(
    String label,
    Set<String> sel,
    List<String> options, {
    IconData icon = Icons.category_outlined,
  }) {
    final txt = sel.isEmpty ? 'All' : '${sel.length} selected';
    return OutlinedButton.icon(
      icon: Icon(icon, size: 16),
      onPressed: () => _pick(label, options, sel),
      label: Text('$label: $txt', overflow: TextOverflow.ellipsis),
      style: OutlinedButton.styleFrom(
        foregroundColor: AppTheme.textPrimary,
        alignment: Alignment.centerLeft,
      ),
    );
  }

  // ── What gets printed / exported / saved ─────────────────────────────────
  String get _outTitle => (_snap?['title'] as String?) ?? _title;

  List<_Line> _snapLines(Map<String, dynamic> snap) => [
        for (final l in (snap['lines'] as List? ?? const []))
          _Line(
            '${l['product_id'] ?? ''}',
            '${l['sku'] ?? ''}',
            '${l['name'] ?? ''}',
            '${l['uom'] ?? ''}',
            (l['rate'] as num?)?.toDouble() ?? 0,
            l['edited'] == true,
            base: (l['base'] as num?)?.toDouble(),
            calc: (l['calc'] as num?)?.toDouble(),
            fx: l['fx'] is Map
                ? Map<String, dynamic>.from(l['fx'] as Map)
                : null,
          ),
      ];

  List<_Line> get _outLines => _snap != null
      ? _snapLines(_snap!)
      : [
          for (final p in _rows)
            _Line(
              p.id,
              p.sku,
              p.name,
              p.uom,
              _rate(p),
              _override.containsKey(p.id),
              base: _base(p),
              calc: _calcRate(p),
              fx: _override.containsKey(p.id) ? null : _pf[p.id]?.toJson(),
            ),
        ];

  Future<void> _prepare() async {
    if (_snap == null &&
        (_source == 'bom' || _pf.values.any((f) => f.source == 'bom'))) {
      await _ensureBomRates();
      if (mounted) setState(() {});
    }
  }

  // ── Save a generated list (manual, for the record) ────────────────────────
  bool _canUpdateSaved(Map<String, dynamic>? r) {
    if (r == null) return false;
    final user = ref.read(currentUserProvider);
    final isAdmin = user?.role == WebUserRole.admin ||
        user?.role == WebUserRole.masterAdmin ||
        user?.role == WebUserRole.superAdmin;
    return isAdmin || r['created_by'] == user?.id;
  }

  // ── Optional customer on a saved list ─────────────────────────────────────
  List<Map<String, dynamic>>? _custCache;

  /// Customers for the optional "Customer" field (read once, page by page).
  Future<List<Map<String, dynamic>>> _customerList() async {
    final have = _custCache;
    if (have != null) return have;
    final orgId = _orgId;
    final out = <Map<String, dynamic>>[];
    if (orgId == null) return out;
    try {
      final db = Supabase.instance.client;
      for (var from = 0;; from += 1000) {
        final page = await db
            .from('customers')
            .select('id, shop_name')
            .eq('org_id', orgId)
            .order('shop_name')
            .range(from, from + 999);
        for (final c in page as List) {
          final n = (c['shop_name'] as String?)?.trim() ?? '';
          if (n.isNotEmpty) out.add({'id': c['id'], 'name': n});
        }
        if ((page as List).length < 1000) break;
      }
    } catch (_) {}
    _custCache = out;
    return out;
  }

  /// The settings entries for the typed customer: its id when the text is exactly
  /// one of the customers' names, otherwise just the typed name.
  Map<String, dynamic> _customerSettings(
    String typed,
    List<Map<String, dynamic>> customers,
  ) {
    final t = typed.trim();
    if (t.isEmpty) return {};
    String? id;
    for (final c in customers) {
      if ('${c['name']}'.toLowerCase() == t.toLowerCase()) {
        id = '${c['id']}';
        break;
      }
    }
    return {'customer_name': t, if (id != null) 'customer_id': id};
  }

  /// "3 days ago" style age of a saved list.
  static String _ageText(DateTime d) {
    final now = DateTime.now();
    final days = DateTime(now.year, now.month, now.day)
        .difference(DateTime(d.year, d.month, d.day))
        .inDays;
    if (days <= 0) return 'today';
    if (days == 1) return 'yesterday';
    if (days < 30) return '$days days ago';
    if (days < 365) {
      final m = days ~/ 30;
      return '$m month${m == 1 ? '' : 's'} ago';
    }
    final y = days ~/ 365;
    return '$y year${y == 1 ? '' : 's'} ago';
  }

  /// Age band used for the headings in the Saved list.
  static String _ageBand(DateTime d) {
    final now = DateTime.now();
    final days = DateTime(now.year, now.month, now.day)
        .difference(DateTime(d.year, d.month, d.day))
        .inDays;
    if (days <= 0) return 'Today';
    if (days == 1) return 'Yesterday';
    if (days < 7) return 'Last 7 days';
    if (days < 30) return 'Last 30 days';
    return 'Older';
  }

  Map<String, dynamic> _currentSettings() => {
        'source': _source,
        'source_label': _sourceLabel,
        'method': _method,
        'method_label': _methodLabel,
        'margin': _margin,
        'main_groups': _mains.toList(),
        'groups': _groups.toList(),
        'sub_groups': _subs.toList(),
        'search': _searchCtrl.text.trim(),
        'picked_products': _pickedIds.length,
        'picked_ids': _pickedIds.toList(),
        if (_remarksCtrl.text.trim().isNotEmpty)
          'remarks': _remarksCtrl.text.trim(),
      };

  /// Remarks for the document: the saved list's when viewing one, else typed.
  String get _outRemarks {
    final snap = _snap;
    if (snap != null) {
      final st = snap['settings'];
      return st is Map ? '${st['remarks'] ?? ''}'.trim() : '';
    }
    return _remarksCtrl.text.trim();
  }

  List<Map<String, dynamic>> _linesJson(List<_Line> lines) => [
        for (final l in lines)
          {
            'product_id': l.productId,
            'sku': l.sku,
            'name': l.name,
            'uom': l.uom,
            'rate': double.parse(l.rate.toStringAsFixed(4)),
            'edited': l.edited,
            if (l.base != null)
              'base': double.parse(l.base!.toStringAsFixed(4)),
            if (l.calc != null)
              'calc': double.parse(l.calc!.toStringAsFixed(4)),
            if (l.fx != null) 'fx': l.fx,
          },
      ];

  /// Overwrite the saved list being edited (the previous version is kept in
  /// its history by SQL 343).
  Future<void> _updateSaved() async {
    final ed = _editing;
    if (ed == null) return;
    await _prepare();
    final lines = _outLines;
    if (lines.isEmpty || !mounted) return;
    final nameCtrl = TextEditingController(text: '${ed['name'] ?? ''}');
    final notesCtrl = TextEditingController(text: '${ed['notes'] ?? ''}');
    final customers = await _customerList();
    final custCtrl = TextEditingController(
      text: '${(ed['settings'] as Map?)?['customer_name'] ?? ''}',
    );
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          'Update "${ed['name']}"',
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
        ),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Replaces the saved lines and rates with these ${lines.length} lines'
                '${_override.isEmpty ? '' : ' (including ${_override.length} edited rate${_override.length == 1 ? '' : 's'})'}. '
                'The previous version is kept in its history.',
                style: const TextStyle(
                  fontSize: 12.5,
                  color: AppTheme.textSecondary,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 14),
              TextField(
                controller: nameCtrl,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: 'Name *',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              _CustomerField(controller: custCtrl, customers: customers),
              const SizedBox(height: 10),
              TextField(
                controller: notesCtrl,
                maxLines: 3,
                minLines: 2,
                decoration: const InputDecoration(
                  labelText: 'Notes (optional)',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton.icon(
            onPressed: () => Navigator.pop(ctx, true),
            icon: const Icon(Icons.save_outlined, size: 16),
            label: const Text('Update'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final name = nameCtrl.text.trim();
    if (name.isEmpty) {
      _toast('Give it a name');
      return;
    }
    final user = ref.read(currentUserProvider);
    try {
      await Supabase.instance.client.from('price_list_snapshots').update({
        'title': _title,
        'name': name,
        'notes': notesCtrl.text.trim().isEmpty ? null : notesCtrl.text.trim(),
        'settings': {
          ..._currentSettings(),
          ..._customerSettings(custCtrl.text, customers),
        },
        'lines': _linesJson(lines),
        'item_count': lines.length,
        'edited_count': lines.where((l) => l.edited).length,
        'updated_by': user?.id,
        'updated_by_name': user?.name,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', ed['id'] as String);
      final id = ed['id'] as String;
      setState(() => _editing = null);
      await _loadSnap(id); // show the updated list
      _toast('Updated "$name"');
    } catch (e) {
      _toast(
        e.toString().contains('updated_')
            ? 'This feature isn\'t set up yet — please contact Opstation support.'
            : 'Could not update: $e',
      );
    }
  }

  /// Reopen a saved list in the generator: same settings, same products, same
  /// manually edited rates. Then Update it, or Save as new.
  Future<void> _editSnap() async {
    final s = _snap;
    if (s == null) return;
    final st = Map<String, dynamic>.from(s['settings'] as Map? ?? {});
    final lines = List<Map<String, dynamic>>.from(
      (s['lines'] as List? ?? const []).map(
        (e) => Map<String, dynamic>.from(e as Map),
      ),
    );
    final known = {for (final p in _products) p.id};
    final missing =
        lines.where((l) => !known.contains('${l['product_id']}')).length;
    _searchCtrl.text = (st['search'] as String?) ?? '';
    _remarksCtrl.text = '${st['remarks'] ?? ''}';
    setState(() {
      _source = (st['source'] as String?) ?? 'purchase';
      _method = (st['method'] as String?) ?? 'markup';
      final m = (st['margin'] as num?)?.toDouble();
      _marginCtrl.text = m == null
          ? ''
          : (m == m.roundToDouble() ? m.toStringAsFixed(0) : m.toString());
      _title =
          (s['title'] as String?) == 'Cost Sheet' ? 'Cost Sheet' : 'Price List';
      _mains
        ..clear()
        ..addAll(List<String>.from(st['main_groups'] as List? ?? const []));
      _groups
        ..clear()
        ..addAll(List<String>.from(st['groups'] as List? ?? const []));
      _subs
        ..clear()
        ..addAll(List<String>.from(st['sub_groups'] as List? ?? const []));
      // Pin exactly the products that were on the saved list.
      _pickedIds
        ..clear()
        ..addAll(lines.map((l) => '${l['product_id']}').where(known.contains));
      _override.clear();
      _pf.clear();
      _excluded.clear();
      for (final l in lines) {
        final pid = '${l['product_id']}';
        if (l['edited'] == true && known.contains(pid))
          _override[pid] = (l['rate'] as num?)?.toDouble() ?? 0;
        final fx = _Fx.fromJson(l['fx']);
        if (fx != null && l['edited'] != true && known.contains(pid))
          _pf[pid] = fx;
      }
      _editing = {
        'id': s['id'],
        'name': s['name'],
        'notes': s['notes'],
        'title': s['title'],
        'created_by': s['created_by'],
      };
      _snap = null;
    });
    if (_source == 'bom' || _pf.values.any((f) => f.source == 'bom')) {
      await _ensureBomRates();
      if (mounted) setState(() {});
    }
    if (missing > 0)
      _toast(
        '$missing product${missing == 1 ? ' is' : 's are'} no longer active and left out.',
      );
  }

  Future<void> _save() async {
    await _prepare();
    final lines = _outLines;
    if (lines.isEmpty || !mounted) return;
    final nameCtrl = TextEditingController(
      text: _editing != null
          ? '${_editing!['name']} (copy)'
          : '$_title – ${DateFormat('d MMM y').format(DateTime.now())}',
    );
    final notesCtrl = TextEditingController(
      text: (_editing?['notes'] as String?) ?? '',
    );
    final customers = await _customerList();
    final custCtrl = TextEditingController(
      text: '${(_editing?['settings'] as Map?)?['customer_name'] ?? ''}',
    );
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          'Save $_title',
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
        ),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Keeps a copy of these ${lines.length} lines and rates exactly as they are now'
                '${_override.isEmpty ? '' : ' (including ${_override.length} edited rate${_override.length == 1 ? '' : 's'})'}'
                ', with the settings used.',
                style: const TextStyle(
                  fontSize: 12.5,
                  color: AppTheme.textSecondary,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 14),
              TextField(
                controller: nameCtrl,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: 'Name *',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              _CustomerField(controller: custCtrl, customers: customers),
              const SizedBox(height: 10),
              TextField(
                controller: notesCtrl,
                maxLines: 3,
                minLines: 2,
                decoration: const InputDecoration(
                  labelText: 'Notes (optional)',
                  hintText:
                      'e.g. Quoted to Al-Rehman Autos, valid till month end',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton.icon(
            onPressed: () => Navigator.pop(ctx, true),
            icon: const Icon(Icons.bookmark_add_outlined, size: 16),
            label: const Text('Save'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final name = nameCtrl.text.trim();
    if (name.isEmpty) {
      _toast('Give it a name');
      return;
    }
    final user = ref.read(currentUserProvider);
    try {
      await Supabase.instance.client.from('price_list_snapshots').insert({
        'id': 'pls_${DateTime.now().microsecondsSinceEpoch}',
        'org_id': user?.orgId,
        'title': _title,
        'name': name,
        'notes': notesCtrl.text.trim().isEmpty ? null : notesCtrl.text.trim(),
        'settings': {
          ..._currentSettings(),
          ..._customerSettings(custCtrl.text, customers),
        },
        'lines': _linesJson(lines),
        'item_count': lines.length,
        'edited_count': lines.where((l) => l.edited).length,
        'created_by': user?.id,
        'created_by_name': user?.name,
        'created_at': DateTime.now().toUtc().toIso8601String(),
      });
      if (_editing != null) setState(() => _editing = null);
      _toast('Saved "$name"');
    } catch (e) {
      _toast(
        e.toString().contains('price_list_snapshots')
            ? 'This feature isn\'t set up yet — please contact Opstation support.'
            : 'Could not save: $e',
      );
    }
  }

  // ── Delete a line ─────────────────────────────────────────────────────────
  /// Live list: takes the product off this list only (Restore brings them back).
  /// A saved list that is open: removes the line from the saved copy itself.
  Future<void> _removeLine(int index, _Line line) async {
    final snap = _snap;
    if (snap == null) {
      setState(() => _excluded.add(line.productId));
      return;
    }
    final canChange = _canUpdateSaved(snap);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text(
          'Remove this line?',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
        ),
        content: Text(
          canChange
              ? '"${line.name}" will be removed from the saved list "${snap['name']}". This changes the saved copy.'
              : '"${line.name}" will be removed from what you see and print now. You cannot change the saved list "${snap['name']}", so it stays there.',
          style: const TextStyle(fontSize: 13, height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(backgroundColor: AppTheme.danger),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final all = List<Map<String, dynamic>>.from(
      (snap['lines'] as List? ?? const []).map(
        (e) => Map<String, dynamic>.from(e as Map),
      ),
    );
    if (index < 0 || index >= all.length) return;
    all.removeAt(index);
    final next = Map<String, dynamic>.from(snap)
      ..['lines'] = all
      ..['item_count'] = all.length
      ..['edited_count'] = all.where((l) => l['edited'] == true).length;
    if (!canChange) {
      setState(() => _snap = next);
      return;
    }
    try {
      final user = ref.read(currentUserProvider);
      await Supabase.instance.client.from('price_list_snapshots').update({
        'lines': all,
        'item_count': all.length,
        'edited_count': next['edited_count'],
        'updated_by': user?.id,
        'updated_by_name': user?.name,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', snap['id'] as String);
      if (mounted) setState(() => _snap = next);
      _toast('Removed from "${snap['name']}"');
    } catch (e) {
      _toast('Could not update the saved list: $e');
    }
  }

  // ── Move to Quotations (as a draft) ───────────────────────────────────────
  /// Turns the list on screen (live or opened from Saved) into a draft quotation:
  /// every line at its rate, quantity 1, no discount. The draft is edited in Quotations.
  Future<void> _toQuotation() async {
    await _prepare();
    final lines = _outLines.where((l) => l.productId.isNotEmpty).toList();
    if (lines.isEmpty || !mounted) return;
    final user = ref.read(currentUserProvider);
    final orgId = user?.orgId;
    final branchId = ref.read(selectedBranchProvider)?['id'] as String?;
    if (orgId == null) return;
    if (branchId == null) {
      _toast('Choose a branch at the top first.');
      return;
    }
    final nameCtrl = TextEditingController();
    final phoneCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text(
          'Move to Quotations',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
        ),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Makes a draft quotation with these ${lines.length} products at the rates shown, quantity 1 each. '
                'Open it in Quotations to set quantities, discounts and the customer.',
                style: const TextStyle(
                  fontSize: 12.5,
                  color: AppTheme.textSecondary,
                  height: 1.4,
                ),
              ),
              if (_outTitle == 'Cost Sheet') ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFFF7E6),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: const Color(0xFFF5C26B)),
                  ),
                  child: const Text(
                    'This is a cost sheet. The quotation will carry these cost rates as its prices, so change them before it goes to a customer.',
                    style: TextStyle(
                      fontSize: 12,
                      color: Color(0xFF7C4A03),
                      height: 1.4,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              TextField(
                controller: nameCtrl,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: 'Customer / prospect name (optional)',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: phoneCtrl,
                keyboardType: TextInputType.phone,
                decoration: const InputDecoration(
                  labelText: 'Phone (optional)',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton.icon(
            onPressed: () => Navigator.pop(ctx, true),
            icon: const Icon(Icons.request_quote_outlined, size: 16),
            label: const Text('Create draft'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final db = Supabase.instance.client;
    try {
      // The unit of each product (the list only keeps its name).
      final ids = lines.map((l) => l.productId).toSet().toList();
      final uom = <String, dynamic>{};
      for (var i = 0; i < ids.length; i += 200) {
        final r = await db
            .from('products')
            .select('id, base_uom_id')
            .inFilter('id', ids.sublist(i, (i + 200).clamp(0, ids.length)));
        for (final p in r as List) {
          uom['${p['id']}'] = p['base_uom_id'];
        }
      }
      String? vnum;
      try {
        final n = await db.rpc(
          'next_quotation_number',
          params: {'p_org': orgId, 'p_brand': null},
        );
        if (n is String && n.isNotEmpty) vnum = n;
      } catch (_) {}
      if (vnum == null) {
        final y = DateTime.now().year;
        final existing = await db
            .from('quotations')
            .select('voucher_number')
            .eq('org_id', orgId)
            .like('voucher_number', '${await VoucherPrefix.of(orgId)}QT-$y-%');
        var mx = 0;
        for (final r in (existing as List)) {
          final n =
              int.tryParse('${r['voucher_number'] ?? ''}'.split('-').last) ?? 0;
          if (n > mx) mx = n;
        }
        vnum = '${await VoucherPrefix.of(orgId)}QT-$y-${(mx + 1).toString().padLeft(4, '0')}';
      }
      final qid = 'qt_${DateTime.now().microsecondsSinceEpoch}';
      final name = nameCtrl.text.trim();
      final phone = phoneCtrl.text.trim();
      final total = lines.fold<double>(0, (a, l) => a + l.rate);
      await db.from('quotations').insert({
        'id': qid,
        'org_id': orgId,
        'branch_id': branchId,
        'customer_id': null,
        'customer_name_text': name.isEmpty ? null : name,
        'customer_phone_text': phone.isEmpty ? null : phone,
        'voucher_number': vnum,
        'voucher_date': DateFormat('yyyy-MM-dd').format(DateTime.now()),
        'status': 'draft',
        'notes': 'From ${_snap != null ? 'saved ' : ''}$_outTitle',
        'global_discount': 0,
        'global_discount_type': 'fixed',
        'created_by': user?.id,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      });
      final stamp = DateTime.now().microsecondsSinceEpoch;
      var sr = 1;
      await db.from('quotation_items').insert([
        for (final l in lines)
          {
            'id': 'qti_${stamp}_${sr.toString().padLeft(4, '0')}',
            'quotation_id': qid,
            'org_id': orgId,
            'sr_no': sr++,
            'product_id': l.productId,
            'item_name': l.name,
            'uom_id': uom[l.productId],
            'quantity': 1,
            'unit_price': l.rate,
            'discount': 0,
            'discount_type': 'fixed',
            'line_total': l.rate,
          },
      ]);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Draft quotation $vnum created (${lines.length} lines, total ${NumberFormat('#,##0.##').format(total)} for one of each)',
          ),
          behavior: SnackBarBehavior.floating,
          action: SnackBarAction(
            label: 'Open Quotations',
            onPressed: () {
              if (mounted) context.go('/erp/quotation');
            },
          ),
        ),
      );
    } catch (e) {
      _toast('Could not create the quotation: $e');
    }
  }

  void _toast(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(m), behavior: SnackBarBehavior.floating),
    );
  }

  // ── Saved lists ───────────────────────────────────────────────────────────
  Future<void> _openSaved() async {
    final orgId = _orgId;
    if (orgId == null) return;
    List<Map<String, dynamic>> list = [];
    String? err;
    try {
      const cols =
          'id, title, name, notes, item_count, edited_count, created_by, created_by_name, created_at, settings';
      try {
        list = List<Map<String, dynamic>>.from(
          await Supabase.instance.client
              .from('price_list_snapshots')
              .select('$cols, updated_at, updated_by_name, edit_count')
              .eq('org_id', orgId)
              .order('created_at', ascending: false)
              .limit(300),
        );
      } catch (_) {
        // before SQL 343
        list = List<Map<String, dynamic>>.from(
          await Supabase.instance.client
              .from('price_list_snapshots')
              .select(cols)
              .eq('org_id', orgId)
              .order('created_at', ascending: false)
              .limit(300),
        );
      }
    } catch (e) {
      err = e.toString().contains('price_list_snapshots')
          ? 'Saved lists aren\'t set up yet — please contact Opstation support.'
          : '$e';
    }
    if (!mounted) return;
    final user = ref.read(currentUserProvider);
    final isAdmin = user?.role == WebUserRole.admin ||
        user?.role == WebUserRole.masterAdmin ||
        user?.role == WebUserRole.superAdmin;
    final q = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) {
          DateTime activity(Map<String, dynamic> r) {
            final c = DateTime.tryParse('${r['created_at']}')?.toLocal() ??
                DateTime.fromMillisecondsSinceEpoch(0);
            final u = DateTime.tryParse('${r['updated_at'] ?? ''}')?.toLocal();
            return (u != null && u.isAfter(c)) ? u : c;
          }

          final shown = list.where((r) {
            final t = q.text.trim().toLowerCase();
            final cust = '${(r['settings'] as Map?)?['customer_name'] ?? ''}';
            return t.isEmpty ||
                '${r['name']} ${r['notes'] ?? ''} ${r['title']} ${r['created_by_name'] ?? ''} $cust'
                    .toLowerCase()
                    .contains(t);
          }).toList()
            ..sort((a, b) => activity(b).compareTo(activity(a)));
          // Newest first, with a heading for each age band.
          final entries = <Object>[];
          String? lastBand;
          for (final r in shown) {
            final band = _ageBand(activity(r));
            if (band != lastBand) {
              entries.add(band);
              lastBand = band;
            }
            entries.add(r);
          }
          return AlertDialog(
            title: const Text(
              'Saved price lists & cost sheets',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
            ),
            content: SizedBox(
              width: 640,
              height: 480,
              child: err != null
                  ? Center(
                      child: Text(
                        err,
                        style: const TextStyle(color: AppTheme.danger),
                      ),
                    )
                  : Column(
                      children: [
                        TextField(
                          controller: q,
                          onChanged: (_) => setD(() {}),
                          decoration: const InputDecoration(
                            hintText: 'Search name, notes, person…',
                            prefixIcon: Icon(Icons.search, size: 18),
                            isDense: true,
                            border: OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Expanded(
                          child: shown.isEmpty
                              ? const Center(
                                  child: Text(
                                    'Nothing saved yet. Use Save on a generated list to keep a record.',
                                    style: TextStyle(
                                      color: AppTheme.textSecondary,
                                    ),
                                  ),
                                )
                              : ListView.separated(
                                  itemCount: entries.length,
                                  separatorBuilder: (_, i) =>
                                      (entries[i] is String ||
                                              entries[i + 1] is String)
                                          ? const SizedBox.shrink()
                                          : const Divider(height: 1),
                                  itemBuilder: (_, i) {
                                    final e = entries[i];
                                    if (e is String) {
                                      return Padding(
                                        padding: EdgeInsets.fromLTRB(
                                          6,
                                          i == 0 ? 2 : 14,
                                          6,
                                          4,
                                        ),
                                        child: Text(
                                          e.toUpperCase(),
                                          style: const TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w800,
                                            letterSpacing: 0.6,
                                            color: AppTheme.textSecondary,
                                          ),
                                        ),
                                      );
                                    }
                                    final r = e as Map<String, dynamic>;
                                    final st = Map<String, dynamic>.from(
                                      r['settings'] as Map? ?? {},
                                    );
                                    final when = DateTime.tryParse(
                                      '${r['created_at']}',
                                    )?.toLocal();
                                    final isCost = r['title'] == 'Cost Sheet';
                                    final canDelete =
                                        isAdmin || r['created_by'] == user?.id;
                                    return ListTile(
                                      dense: true,
                                      contentPadding:
                                          const EdgeInsets.symmetric(
                                        horizontal: 6,
                                      ),
                                      leading: CircleAvatar(
                                        radius: 16,
                                        backgroundColor: (isCost
                                                ? Colors.deepPurple
                                                : AppTheme.primary)
                                            .withValues(alpha: 0.1),
                                        child: Icon(
                                          isCost
                                              ? Icons.calculate_outlined
                                              : Icons.sell_outlined,
                                          size: 16,
                                          color: isCost
                                              ? Colors.deepPurple
                                              : AppTheme.primary,
                                        ),
                                      ),
                                      title: Text(
                                        '${r['name']}',
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w700,
                                          fontSize: 13.5,
                                        ),
                                      ),
                                      subtitle: Text(
                                        '${'${st['customer_name'] ?? ''}'.isEmpty ? '' : 'Customer: ${st['customer_name']}\n'}'
                                        '${r['title']} · ${r['item_count'] ?? 0} items'
                                        '${(r['edited_count'] ?? 0) > 0 ? ' · ${r['edited_count']} edited' : ''}'
                                        ' · ${st['source_label'] ?? st['source'] ?? ''} ${st['margin'] ?? ''}%'
                                        '\n${r['created_by_name'] ?? '—'} · ${when == null ? '' : '${DateFormat(orgTime('d MMM y, h:mm a')).format(when)} (${_ageText(activity(r))})'}'
                                        '${r['updated_at'] != null ? ' · updated${r['updated_by_name'] != null ? ' by ${r['updated_by_name']}' : ''} ${DateFormat('d MMM y').format(DateTime.parse('${r['updated_at']}').toLocal())}' : ''}'
                                        '${(r['notes'] as String?)?.isNotEmpty == true ? '\n${r['notes']}' : ''}',
                                        style: const TextStyle(
                                          fontSize: 11.5,
                                          height: 1.35,
                                        ),
                                      ),
                                      isThreeLine: true,
                                      onTap: () async {
                                        Navigator.pop(ctx);
                                        await _loadSnap(r['id'] as String);
                                      },
                                      trailing: canDelete
                                          ? IconButton(
                                              tooltip: 'Delete',
                                              icon: const Icon(
                                                Icons.delete_outline,
                                                size: 18,
                                                color: AppTheme.danger,
                                              ),
                                              onPressed: () async {
                                                final yes =
                                                    await showDialog<bool>(
                                                  context: ctx,
                                                  builder: (c2) => AlertDialog(
                                                    title: const Text(
                                                      'Delete saved list?',
                                                    ),
                                                    content: Text(
                                                      '"${r['name']}" will be removed. This can\'t be undone.',
                                                    ),
                                                    actions: [
                                                      TextButton(
                                                        onPressed: () =>
                                                            Navigator.pop(
                                                          c2,
                                                          false,
                                                        ),
                                                        child: const Text(
                                                          'Cancel',
                                                        ),
                                                      ),
                                                      TextButton(
                                                        onPressed: () =>
                                                            Navigator.pop(
                                                          c2,
                                                          true,
                                                        ),
                                                        child: const Text(
                                                          'Delete',
                                                          style: TextStyle(
                                                            color:
                                                                AppTheme.danger,
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                );
                                                if (yes != true) return;
                                                try {
                                                  await Supabase.instance.client
                                                      .from(
                                                        'price_list_snapshots',
                                                      )
                                                      .delete()
                                                      .eq(
                                                        'id',
                                                        r['id'] as String,
                                                      );
                                                  setD(
                                                    () => list.removeWhere(
                                                      (x) => x['id'] == r['id'],
                                                    ),
                                                  );
                                                  if (mounted &&
                                                      (_snap?['id'] ==
                                                              r['id'] ||
                                                          _editing?['id'] ==
                                                              r['id'])) {
                                                    setState(() {
                                                      if (_snap?['id'] ==
                                                          r['id']) _snap = null;
                                                      if (_editing?['id'] ==
                                                          r['id'])
                                                        _editing = null;
                                                    });
                                                  }
                                                } catch (e) {
                                                  _toast(
                                                    'Could not delete: $e',
                                                  );
                                                }
                                              },
                                            )
                                          : null,
                                    );
                                  },
                                ),
                        ),
                      ],
                    ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Close'),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _loadSnap(String id) async {
    try {
      final row = await Supabase.instance.client
          .from('price_list_snapshots')
          .select()
          .eq('id', id)
          .single();
      if (mounted)
        setState(() {
          _snap = Map<String, dynamic>.from(row);
          _editing = null;
        });
    } catch (e) {
      _toast('Could not open: $e');
    }
  }

  Widget _snapBanner(bool mobile) {
    final s = _snap!;
    final st = Map<String, dynamic>.from(s['settings'] as Map? ?? {});
    final when = DateTime.tryParse('${s['created_at']}')?.toLocal();
    return Container(
      constraints: const BoxConstraints(maxWidth: 1040),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
      decoration: BoxDecoration(
        color: const Color(0xFFEEF2FF),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFC7D2FE)),
      ),
      child: Flex(
        direction: mobile ? Axis.vertical : Axis.horizontal,
        crossAxisAlignment:
            mobile ? CrossAxisAlignment.stretch : CrossAxisAlignment.center,
        children: [
          if (!mobile) ...[
            const Icon(Icons.bookmark, size: 20, color: Color(0xFF3730A3)),
            const SizedBox(width: 10),
          ],
          Flexible(
            fit: mobile ? FlexFit.loose : FlexFit.tight,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Saved: ${s['name']}',
                  style: const TextStyle(
                    fontWeight: FontWeight.w800,
                    color: Color(0xFF312E81),
                  ),
                ),
                Text(
                  '${s['title']} · ${s['item_count'] ?? 0} items · ${st['source_label'] ?? st['source'] ?? ''}, '
                  '${st['margin'] ?? ''}% ${st['method_label'] ?? ''} · saved by ${s['created_by_name'] ?? '—'}'
                  '${when == null ? '' : ' on ${DateFormat(orgTime('d MMM y, h:mm a')).format(when)}'}'
                  '${s['updated_at'] != null ? ' · last updated${s['updated_by_name'] != null ? ' by ${s['updated_by_name']}' : ''} on ${DateFormat(orgTime('d MMM y, h:mm a')).format(DateTime.parse('${s['updated_at']}').toLocal())}' : ''}',
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: Color(0xFF4338CA),
                  ),
                ),
                if ((s['notes'] as String?)?.isNotEmpty == true)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text(
                      '${s['notes']}',
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppTheme.textPrimary,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (mobile) const SizedBox(height: 8),
          Wrap(
            spacing: 4,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              OutlinedButton.icon(
                onPressed: _loading ? null : _editSnap,
                icon: const Icon(Icons.edit_outlined, size: 16),
                label: const Text('Edit'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: const Color(0xFF3730A3),
                ),
              ),
              TextButton.icon(
                onPressed: () => setState(() => _snap = null),
                icon: const Icon(Icons.close, size: 16),
                label: const Text('Back to generator'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Shown while a saved list is open for editing in the generator.
  Widget _editingBanner() {
    final ed = _editing!;
    final canUpdate = _canUpdateSaved(ed);
    return Container(
      constraints: const BoxConstraints(maxWidth: 1040),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF7E6),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFF5C26B)),
      ),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 6,
        children: [
          const Icon(Icons.edit_note, size: 20, color: Color(0xFF92400E)),
          Text(
            'Editing saved: ${ed['name']}',
            style: const TextStyle(
              fontWeight: FontWeight.w800,
              color: Color(0xFF7C4A03),
            ),
          ),
          if (canUpdate)
            ElevatedButton.icon(
              onPressed: _updateSaved,
              icon: const Icon(Icons.save_outlined, size: 16),
              label: const Text('Update'),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFB45309),
                foregroundColor: Colors.white,
                visualDensity: VisualDensity.compact,
              ),
            )
          else
            const Text(
              'Only its creator or an admin can update it — use Save as new.',
              style: TextStyle(fontSize: 11.5, color: Color(0xFF92400E)),
            ),
          OutlinedButton.icon(
            onPressed: _save,
            icon: const Icon(Icons.bookmark_add_outlined, size: 16),
            label: const Text('Save as new'),
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
            ),
          ),
          TextButton(
            onPressed: () async {
              final id = ed['id'] as String;
              setState(() => _editing = null);
              await _loadSnap(id);
            },
            child: const Text('Cancel edit'),
          ),
        ],
      ),
    );
  }

  Future<void> _generatePdf() async {
    await _prepare();
    final rows = _outLines;
    if (rows.isEmpty) return;
    final org = ref.read(currentUserProvider)?.orgName ?? '';
    // Customer-facing document: heading + org + generated timestamp ONLY.
    // Never print margin %, cost source, or group scope (confidential).
    final stamp = DateFormat(orgTime('d MMM y, h:mm a')).format(DateTime.now());

    final doc = pw.Document();
    doc.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.all(28),
        build: (ctx) => [
          if (org.isNotEmpty)
            pw.Text(
              org,
              style: pw.TextStyle(fontSize: 11, color: PdfColors.grey700),
            ),
          pw.Text(
            _outTitle,
            style: pw.TextStyle(fontSize: 20, fontWeight: pw.FontWeight.bold),
          ),
          pw.SizedBox(height: 2),
          pw.Text(
            'Generated: $stamp',
            style: pw.TextStyle(fontSize: 9.5, color: PdfColors.grey700),
          ),
          pw.SizedBox(height: 12),
          pw.TableHelper.fromTextArray(
            headers: const ['Sr.#', 'SKU', 'Product Name', 'UOM', 'Rate'],
            data: [
              for (var i = 0; i < rows.length; i++)
                [
                  '${i + 1}',
                  rows[i].sku,
                  rows[i].name,
                  rows[i].uom,
                  _qty.format(rows[i].rate),
                ],
            ],
            headerStyle: pw.TextStyle(
              fontSize: 9.5,
              fontWeight: pw.FontWeight.bold,
            ),
            cellStyle: const pw.TextStyle(fontSize: 9.5),
            headerDecoration: const pw.BoxDecoration(color: PdfColors.grey200),
            columnWidths: {
              0: const pw.FixedColumnWidth(34),
              1: const pw.FixedColumnWidth(60),
              2: const pw.FlexColumnWidth(4),
              3: const pw.FixedColumnWidth(44),
              4: const pw.FixedColumnWidth(64),
            },
            cellAlignments: const {
              0: pw.Alignment.centerLeft,
              3: pw.Alignment.center,
              4: pw.Alignment.centerRight,
            },
          ),
          if (_outRemarks.isNotEmpty) ...[
            pw.SizedBox(height: 16),
            pw.Text(
              'Remarks',
              style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold),
            ),
            pw.SizedBox(height: 4),
            pw.Container(
              width: double.infinity,
              padding: const pw.EdgeInsets.all(8),
              decoration: pw.BoxDecoration(
                border: pw.Border.all(color: PdfColors.grey400, width: 0.6),
              ),
              child: pw.Text(
                _outRemarks,
                style: const pw.TextStyle(fontSize: 9.5, lineSpacing: 2),
              ),
            ),
          ],
        ],
      ),
    );
    await outputPdf(await doc.save(), _outTitle);
  }

  Future<void> _exportExcel() async {
    await _prepare();
    final rows = _outLines;
    if (rows.isEmpty) return;
    final title = _outTitle;
    final org = ref.read(currentUserProvider)?.orgName ?? '';
    final stamp = DateFormat(orgTime('d MMM y, h:mm a')).format(DateTime.now());
    final excel = xls.Excel.createExcel();
    final sheetName = title;
    final sheet = excel[sheetName];
    final def = excel.getDefaultSheet();
    if (def != null && def != sheetName) excel.delete(def);

    // Same customer-facing content as the PDF (heading, org, timestamp, table) —
    // styled to match it. No margin / cost source / scope (confidential).
    xls.ExcelColor c(String hex) => xls.ExcelColor.fromHexString(hex);
    final thin = xls.Border(
      borderStyle: xls.BorderStyle.Thin,
      borderColorHex: c('#CBD5E1'),
    );
    final head = xls.Border(
      borderStyle: xls.BorderStyle.Thin,
      borderColorHex: c('#1E3A8A'),
    );
    xls.CellIndex at(int col, int row) =>
        xls.CellIndex.indexByColumnRow(columnIndex: col, rowIndex: row);
    const lastCol = 4; // A..E

    final orgStyle = xls.CellStyle(
      bold: true,
      fontSize: 11,
      fontColorHex: c('#475569'),
    );
    final titleStyle = xls.CellStyle(
      bold: true,
      fontSize: 18,
      fontColorHex: c('#1E3A8A'),
    );
    final stampStyle = xls.CellStyle(
      italic: true,
      fontSize: 9,
      fontColorHex: c('#64748B'),
    );
    final hdrStyle = xls.CellStyle(
      bold: true,
      fontSize: 10,
      fontColorHex: c('#FFFFFF'),
      backgroundColorHex: c('#1E3A8A'),
      horizontalAlign: xls.HorizontalAlign.Center,
      verticalAlign: xls.VerticalAlign.Center,
      leftBorder: head,
      rightBorder: head,
      topBorder: head,
      bottomBorder: head,
    );
    xls.CellStyle body({
      bool zebra = false,
      xls.HorizontalAlign align = xls.HorizontalAlign.Left,
      bool bold = false,
      bool money = false,
    }) =>
        xls.CellStyle(
          fontSize: 10,
          bold: bold,
          backgroundColorHex: zebra ? c('#F1F5F9') : c('#FFFFFF'),
          horizontalAlign: align,
          verticalAlign: xls.VerticalAlign.Center,
          leftBorder: thin,
          rightBorder: thin,
          topBorder: thin,
          bottomBorder: thin,
          numberFormat:
              money ? xls.NumFormat.standard_4 : xls.NumFormat.standard_0,
        );

    var r = 0;
    if (org.isNotEmpty) {
      sheet.merge(
        at(0, r),
        at(lastCol, r),
        customValue: xls.TextCellValue(org),
      );
      sheet.cell(at(0, r)).cellStyle = orgStyle;
      r++;
    }
    sheet.merge(
      at(0, r),
      at(lastCol, r),
      customValue: xls.TextCellValue(title),
    );
    sheet.cell(at(0, r)).cellStyle = titleStyle;
    sheet.setRowHeight(r, 28);
    r++;
    sheet.merge(
      at(0, r),
      at(lastCol, r),
      customValue: xls.TextCellValue('Generated: $stamp'),
    );
    sheet.cell(at(0, r)).cellStyle = stampStyle;
    r += 2; // blank spacer row

    const headers = ['Sr.#', 'SKU', 'Product Name', 'UOM', 'Rate'];
    for (var i = 0; i < headers.length; i++) {
      sheet.updateCell(
        at(i, r),
        xls.TextCellValue(headers[i]),
        cellStyle: hdrStyle,
      );
    }
    sheet.setRowHeight(r, 22);
    r++;

    for (var i = 0; i < rows.length; i++) {
      final p = rows[i];
      final z = i.isOdd;
      sheet.updateCell(
        at(0, r),
        xls.IntCellValue(i + 1),
        cellStyle: body(zebra: z, align: xls.HorizontalAlign.Center),
      );
      sheet.updateCell(
        at(1, r),
        xls.TextCellValue(p.sku),
        cellStyle: body(zebra: z),
      );
      sheet.updateCell(
        at(2, r),
        xls.TextCellValue(p.name),
        cellStyle: body(zebra: z),
      );
      sheet.updateCell(
        at(3, r),
        xls.TextCellValue(p.uom),
        cellStyle: body(zebra: z, align: xls.HorizontalAlign.Center),
      );
      sheet.updateCell(
        at(4, r),
        xls.DoubleCellValue(double.parse(p.rate.toStringAsFixed(2))),
        cellStyle: body(
          zebra: z,
          align: xls.HorizontalAlign.Right,
          bold: true,
          money: true,
        ),
      );
      r++;
    }

    r++;
    sheet.merge(
      at(0, r),
      at(lastCol, r),
      customValue: xls.TextCellValue(
        '${rows.length} item${rows.length == 1 ? '' : 's'}',
      ),
    );
    sheet.cell(at(0, r)).cellStyle = stampStyle;

    final remarks = _outRemarks;
    if (remarks.isNotEmpty) {
      r += 2;
      sheet.merge(
        at(0, r),
        at(lastCol, r),
        customValue: xls.TextCellValue('Remarks'),
      );
      sheet.cell(at(0, r)).cellStyle = xls.CellStyle(
        bold: true,
        fontSize: 11,
        fontColorHex: c('#1E3A8A'),
      );
      for (final line in remarks.split('\n')) {
        r++;
        sheet.merge(
          at(0, r),
          at(lastCol, r),
          customValue: xls.TextCellValue(line),
        );
        sheet.cell(at(0, r)).cellStyle = xls.CellStyle(fontSize: 10);
      }
    }

    sheet.setColumnWidth(0, 7);
    sheet.setColumnWidth(1, 14);
    sheet.setColumnWidth(2, 52);
    sheet.setColumnWidth(3, 9);
    sheet.setColumnWidth(4, 15);

    excel.save(
      fileName:
          '${title.toLowerCase().replaceAll(' ', '-')}-${DateFormat('yyyyMMdd').format(DateTime.now())}.xlsx',
    );
  }

  @override
  Widget build(BuildContext context) {
    final rows = _rows;
    return LayoutBuilder(
      builder: (context, c) {
        final mobile = c.maxWidth < 640;
        // Width inside the controls card on a phone (page padding + card padding + border).
        final avail = (c.maxWidth - 32 - 28 - 2).clamp(120.0, 1040.0);
        return Container(
          color: AppTheme.background,
          padding: EdgeInsets.all(mobile ? 16 : 28),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Price List Generator',
                  style: TextStyle(
                    fontSize: mobile ? 22 : 28,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  'Pick the groups, a margin and a cost source, then generate a printable price list.',
                  style: TextStyle(color: AppTheme.textSecondary),
                ),
                const SizedBox(height: 16),
                if (_loading)
                  const SizedBox(
                    height: 300,
                    child: Center(child: CircularProgressIndicator()),
                  )
                else if (_error != null)
                  SizedBox(
                    height: 300,
                    child: Center(
                      child: Text(
                        'Failed to load: $_error',
                        style: const TextStyle(color: AppTheme.danger),
                      ),
                    ),
                  )
                else ...[
                  Container(
                    constraints: const BoxConstraints(maxWidth: 1040),
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: AppTheme.border),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 12,
                          runSpacing: 10,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            SizedBox(
                              width: mobile ? double.infinity : 240,
                              child: _filterChip(
                                'Main Group',
                                _mains,
                                _mainOptions,
                                icon: Icons.folder_outlined,
                              ),
                            ),
                            SizedBox(
                              width: mobile ? double.infinity : 240,
                              child: _filterChip(
                                'Group',
                                _groups,
                                _groupOptions,
                                icon: Icons.folder_open_outlined,
                              ),
                            ),
                            SizedBox(
                              width: mobile ? double.infinity : 240,
                              child: _filterChip(
                                'Sub Group',
                                _subs,
                                _subOptions,
                                icon: Icons.subdirectory_arrow_right,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        // Brand / keyword narrowing + explicit product picker
                        Wrap(
                          spacing: 12,
                          runSpacing: 10,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            SizedBox(
                              width: mobile ? double.infinity : 320,
                              child: TextField(
                                controller: _searchCtrl,
                                decoration: InputDecoration(
                                  labelText: 'Search brand / product / SKU',
                                  hintText:
                                      'e.g. Alfa  ·  Honda  ·  Air Filter',
                                  prefixIcon:
                                      const Icon(Icons.search, size: 18),
                                  isDense: true,
                                  border: const OutlineInputBorder(),
                                  suffixIcon: _searchCtrl.text.isEmpty
                                      ? null
                                      : IconButton(
                                          icon:
                                              const Icon(Icons.clear, size: 16),
                                          onPressed: () => _searchCtrl.clear(),
                                        ),
                                ),
                              ),
                            ),
                            OutlinedButton.icon(
                              onPressed: _pickProducts,
                              icon: const Icon(Icons.checklist_rtl, size: 18),
                              label: Text(
                                _pickedIds.isEmpty
                                    ? 'Choose specific products…'
                                    : 'Chosen: ${_pickedIds.length}',
                              ),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: AppTheme.primary,
                              ),
                            ),
                            if (_pickedIds.isNotEmpty)
                              TextButton.icon(
                                onPressed: () =>
                                    setState(() => _pickedIds.clear()),
                                icon: const Icon(Icons.close, size: 15),
                                label: const Text('Use all filtered instead'),
                              ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 12,
                          runSpacing: 10,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            SizedBox(
                              width: mobile ? avail : 150,
                              child: TextField(
                                controller: _marginCtrl,
                                keyboardType:
                                    const TextInputType.numberWithOptions(
                                  decimal: true,
                                ),
                                onChanged: (_) => setState(() {}),
                                decoration: const InputDecoration(
                                  labelText: 'Margin %',
                                  hintText: '15',
                                  isDense: true,
                                  border: OutlineInputBorder(),
                                  suffixText: '%',
                                ),
                              ),
                            ),
                            SizedBox(
                              width: mobile ? avail : 220,
                              child: DropdownButtonFormField<String>(
                                isExpanded: true,
                                value: _source,
                                isDense: true,
                                decoration: const InputDecoration(
                                  labelText: 'Source of cost',
                                  isDense: true,
                                  border: OutlineInputBorder(),
                                ),
                                items: const [
                                  DropdownMenuItem(
                                    value: 'purchase',
                                    child: Text('Purchase (cost price)'),
                                  ),
                                  DropdownMenuItem(
                                    value: 'selling',
                                    child: Text('Selling (selling price)'),
                                  ),
                                  DropdownMenuItem(
                                    value: 'bom',
                                    child: Text('BoM (recipe roll-up)'),
                                  ),
                                ],
                                onChanged: (v) async {
                                  setState(() => _source = v ?? 'purchase');
                                  // Load the recipe costs straight away, so the table shows
                                  // BoM rates now (not purchase cost until the PDF is made).
                                  if (_source == 'bom') {
                                    await _ensureBomRates();
                                    if (mounted) setState(() {});
                                  }
                                },
                              ),
                            ),
                            SizedBox(
                              width: mobile ? avail : 240,
                              child: DropdownButtonFormField<String>(
                                isExpanded: true,
                                value: _method,
                                isDense: true,
                                decoration: const InputDecoration(
                                  labelText: 'Costing method',
                                  isDense: true,
                                  border: OutlineInputBorder(),
                                ),
                                items: const [
                                  DropdownMenuItem(
                                    value: 'markup',
                                    child: Text('Markup on cost'),
                                  ),
                                  DropdownMenuItem(
                                    value: 'margin',
                                    child: Text('Margin on price'),
                                  ),
                                ],
                                onChanged: (v) =>
                                    setState(() => _method = v ?? 'markup'),
                              ),
                            ),
                            SizedBox(
                              width: mobile ? avail : 180,
                              child: DropdownButtonFormField<String>(
                                isExpanded: true,
                                value: _title,
                                isDense: true,
                                decoration: const InputDecoration(
                                  labelText: 'Document title',
                                  isDense: true,
                                  border: OutlineInputBorder(),
                                ),
                                items: const [
                                  DropdownMenuItem(
                                    value: 'Price List',
                                    child: Text('Price List'),
                                  ),
                                  DropdownMenuItem(
                                    value: 'Cost Sheet',
                                    child: Text('Cost Sheet'),
                                  ),
                                ],
                                onChanged: (v) =>
                                    setState(() => _title = v ?? 'Price List'),
                              ),
                            ),
                            ElevatedButton.icon(
                              onPressed: (rows.isEmpty && _snap == null)
                                  ? null
                                  : _generatePdf,
                              icon: const Icon(
                                Icons.picture_as_pdf_outlined,
                                size: 18,
                              ),
                              label: const Text('PDF / Print'),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: AppTheme.primary,
                                foregroundColor: Colors.white,
                              ),
                            ),
                            OutlinedButton.icon(
                              onPressed: (rows.isEmpty && _snap == null)
                                  ? null
                                  : _exportExcel,
                              icon: const Icon(
                                Icons.table_view_outlined,
                                size: 18,
                              ),
                              label: const Text('Excel'),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: const Color(0xFF1D6F42),
                              ),
                            ),
                            if (_snap == null && _editing == null)
                              OutlinedButton.icon(
                                onPressed: rows.isEmpty ? null : _save,
                                icon: const Icon(
                                  Icons.bookmark_add_outlined,
                                  size: 18,
                                ),
                                label: const Text('Save'),
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: const Color(0xFF3730A3),
                                ),
                              ),
                            OutlinedButton.icon(
                              onPressed: (rows.isEmpty && _snap == null)
                                  ? null
                                  : _toQuotation,
                              icon: const Icon(
                                Icons.request_quote_outlined,
                                size: 18,
                              ),
                              label: const Text('To Quotation'),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: const Color(0xFF0F766E),
                              ),
                            ),
                            TextButton.icon(
                              onPressed: _openSaved,
                              icon: const Icon(
                                Icons.bookmarks_outlined,
                                size: 18,
                              ),
                              label: const Text('Saved'),
                              style: TextButton.styleFrom(
                                foregroundColor: const Color(0xFF3730A3),
                              ),
                            ),
                          ],
                        ),
                        if (_snap == null) ...[
                          const SizedBox(height: 10),
                          TextField(
                            controller: _remarksCtrl,
                            minLines: 1,
                            maxLines: 5,
                            onChanged: (_) => setState(() {}),
                            decoration: const InputDecoration(
                              labelText: 'Remarks / terms (optional)',
                              hintText:
                                  'e.g. Prices valid till 31 Oct · Ex-factory Lahore · 50% advance, balance on delivery',
                              helperText:
                                  'Printed at the end of the PDF and Excel only when filled in.',
                              isDense: true,
                              border: OutlineInputBorder(),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (_snap == null && _editing != null) _editingBanner(),
                  if (_snap != null)
                    _snapBanner(mobile)
                  else
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      children: [
                        Text(
                          '${rows.length} product(s)  ·  Rate = $_sourceLabel, ${_qty.format(_margin)}% ($_methodLabel)'
                          '  ·  tap a rate to edit it',
                          style: const TextStyle(
                            fontSize: 12,
                            color: AppTheme.textSecondary,
                          ),
                        ),
                        if (_excluded.isNotEmpty)
                          TextButton.icon(
                            onPressed: () => setState(_excluded.clear),
                            icon: const Icon(Icons.undo, size: 15),
                            label: Text(
                              'Restore ${_excluded.length} removed',
                              style: const TextStyle(fontSize: 12),
                            ),
                            style: TextButton.styleFrom(
                              foregroundColor: const Color(0xFF3730A3),
                              visualDensity: VisualDensity.compact,
                            ),
                          ),
                        if (_override.isNotEmpty || _pf.isNotEmpty)
                          TextButton.icon(
                            onPressed: () => setState(() {
                              _override.clear();
                              _pf.clear();
                            }),
                            icon: const Icon(Icons.restart_alt, size: 15),
                            label: Text(
                              'Reset ${_override.length + _pf.length} edited rate${_override.length + _pf.length == 1 ? '' : 's'}',
                              style: const TextStyle(fontSize: 12),
                            ),
                            style: TextButton.styleFrom(
                              foregroundColor: const Color(0xFFB45309),
                              visualDensity: VisualDensity.compact,
                            ),
                          ),
                      ],
                    ),
                  const SizedBox(height: 8),
                  _preview(_outLines, mobile),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  /// On a phone the Sr.# / SKU / UOM columns are folded into a small line under the name.
  Widget _withMeta(bool mobile, _Line p, Widget main) {
    if (!mobile) return main;
    final meta = [
      if (p.sku.isNotEmpty) p.sku,
      if (p.uom.isNotEmpty) p.uom,
    ].join(' · ');
    if (meta.isEmpty) return main;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        main,
        const SizedBox(height: 2),
        Text(
          meta,
          style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary),
        ),
      ],
    );
  }

  Widget _preview(List<_Line> rows, bool mobile) {
    final live = _snap == null;
    final byId = live ? {for (final p in _rows) p.id: p} : const <String, _P>{};
    return Container(
      constraints: const BoxConstraints(maxWidth: 1040),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppTheme.border),
      ),
      child: rows.isEmpty
          ? const SizedBox(
              height: 200,
              child: Center(
                child: Text(
                  'No products match the selected groups.',
                  style: TextStyle(color: AppTheme.textSecondary),
                ),
              ),
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  decoration: const BoxDecoration(
                    color: AppTheme.background,
                    borderRadius: BorderRadius.vertical(
                      top: Radius.circular(12),
                    ),
                  ),
                  child: Row(
                    children: [
                      if (!mobile) ...const [
                        SizedBox(width: 40, child: Text('Sr.#', style: _hs)),
                        SizedBox(width: 80, child: Text('SKU', style: _hs)),
                      ],
                      Expanded(
                        child: Text(
                          mobile ? 'Product' : 'Product Name',
                          style: _hs,
                        ),
                      ),
                      if (!mobile)
                        const SizedBox(
                          width: 60,
                          child: Text(
                            'UOM',
                            style: _hs,
                            textAlign: TextAlign.center,
                          ),
                        ),
                      SizedBox(
                        width: mobile ? 96 : 110,
                        child: const Text(
                          'Rate',
                          style: _hs,
                          textAlign: TextAlign.right,
                        ),
                      ),
                      const SizedBox(width: 36),
                    ],
                  ),
                ),
                const Divider(height: 1),
                ListView.separated(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  itemCount: rows.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (_, i) {
                    final p = rows[i];
                    return Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: mobile ? 10 : 16,
                        vertical: 9,
                      ),
                      child: Row(
                        children: [
                          if (!mobile)
                            SizedBox(
                              width: 40,
                              child: Text(
                                '${i + 1}',
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: AppTheme.textSecondary,
                                ),
                              ),
                            ),
                          if (!mobile)
                            SizedBox(
                              width: 80,
                              child: Text(
                                p.sku,
                                style: const TextStyle(fontSize: 12),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          Expanded(
                            child: _withMeta(
                              mobile,
                              p,
                              Builder(
                                builder: (_) {
                                  final name = Text(
                                    p.name,
                                    style: const TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                    maxLines: mobile ? 2 : 1,
                                    overflow: TextOverflow.ellipsis,
                                  );
                                  // BoM chosen but this product has no active recipe → its
                                  // purchase cost is used instead. Say so, don't hide it.
                                  final srcUsed = p.edited
                                      ? _source
                                      : (_pf[p.productId]?.source ?? _source);
                                  if (live &&
                                      srcUsed == 'bom' &&
                                      _bomLoaded &&
                                      !_bomRate.containsKey(p.productId)) {
                                    return Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        name,
                                        const SizedBox(height: 2),
                                        const Text(
                                          'No active BoM for this product — rate is from its purchase cost',
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: Color(0xFFB91C1C),
                                          ),
                                        ),
                                      ],
                                    );
                                  }
                                  if (!p.edited && p.fx != null) {
                                    return Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        name,
                                        const SizedBox(height: 2),
                                        Text(
                                          _fxNote(p.fx!, p.rate),
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 11,
                                            color: Color(0xFF1D4ED8),
                                          ),
                                        ),
                                      ],
                                    );
                                  }
                                  if (!p.edited) return name;
                                  // Manually quoted: show what that rate works out to vs the formula.
                                  final src = live ? byId[p.productId] : null;
                                  final basis = src != null
                                      ? _quoteBasis(src, p.rate)
                                      : (_snap != null
                                          ? _savedBasis(p, _snap!)
                                          : null);
                                  if (basis == null) return name;
                                  return Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      name,
                                      const SizedBox(height: 2),
                                      Text(
                                        basis,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 11,
                                          color: Color(0xFF92400E),
                                        ),
                                      ),
                                    ],
                                  );
                                },
                              ),
                            ),
                          ),
                          if (!mobile)
                            SizedBox(
                              width: 60,
                              child: Text(
                                p.uom,
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: AppTheme.textSecondary,
                                ),
                                textAlign: TextAlign.center,
                              ),
                            ),
                          SizedBox(
                            width: mobile ? 96 : 110,
                            child: Builder(
                              builder: (_) {
                                final edited = p.edited || p.fx != null;
                                final src = byId[p.productId];
                                return InkWell(
                                  onTap: (live && src != null)
                                      ? () => _editRate(src)
                                      : null,
                                  borderRadius: BorderRadius.circular(6),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 4,
                                    ),
                                    decoration: BoxDecoration(
                                      color: edited
                                          ? const Color(0xFFFFF7E6)
                                          : null,
                                      borderRadius: BorderRadius.circular(6),
                                      border: Border.all(
                                        color: edited
                                            ? const Color(0xFFF5C26B)
                                            : (live
                                                ? AppTheme.border
                                                : Colors.transparent),
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisAlignment: MainAxisAlignment.end,
                                      children: [
                                        if (live || edited)
                                          Icon(
                                            edited
                                                ? Icons.edit
                                                : Icons.edit_outlined,
                                            size: 11,
                                            color: edited
                                                ? const Color(0xFFB45309)
                                                : AppTheme.textSecondary,
                                          ),
                                        const SizedBox(width: 4),
                                        Flexible(
                                          child: Text(
                                            _qty.format(p.rate),
                                            textAlign: TextAlign.right,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.w700,
                                              color: edited
                                                  ? const Color(0xFF7C4A03)
                                                  : AppTheme.textPrimary,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                          SizedBox(
                            width: 36,
                            child: IconButton(
                              tooltip: 'Remove this line',
                              padding: EdgeInsets.zero,
                              iconSize: 17,
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(
                                Icons.close,
                                color: AppTheme.textSecondary,
                              ),
                              onPressed: () => _removeLine(i, p),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ],
            ),
    );
  }
}

const _hs = TextStyle(
  fontSize: 12,
  fontWeight: FontWeight.w700,
  color: AppTheme.textSecondary,
);

/// Optional "Customer" field for the Save dialogs: type to search the customers,
/// or leave it empty. Free text is allowed (kept as a name only).
class _CustomerField extends StatelessWidget {
  final TextEditingController controller;
  final List<Map<String, dynamic>> customers;
  const _CustomerField({required this.controller, required this.customers});

  @override
  Widget build(BuildContext context) {
    final node = FocusNode();
    return RawAutocomplete<Map<String, dynamic>>(
      textEditingController: controller,
      focusNode: node,
      displayStringForOption: (o) => '${o['name']}',
      optionsBuilder: (v) {
        final t = v.text.trim().toLowerCase();
        if (t.isEmpty) return const Iterable<Map<String, dynamic>>.empty();
        return customers
            .where((c) => '${c['name']}'.toLowerCase().contains(t))
            .take(8);
      },
      fieldViewBuilder: (ctx, ctrl, fn, onSubmit) => TextField(
        controller: ctrl,
        focusNode: fn,
        decoration: const InputDecoration(
          labelText: 'Customer (optional)',
          hintText: 'Type to search customers',
          prefixIcon: Icon(Icons.storefront_outlined, size: 18),
          isDense: true,
          border: OutlineInputBorder(),
        ),
      ),
      optionsViewBuilder: (ctx, onSelected, options) => Align(
        alignment: Alignment.topLeft,
        child: Material(
          elevation: 4,
          borderRadius: BorderRadius.circular(8),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420, maxHeight: 240),
            child: ListView(
              padding: EdgeInsets.zero,
              shrinkWrap: true,
              children: [
                for (final o in options)
                  ListTile(
                    dense: true,
                    title: Text('${o['name']}'),
                    onTap: () => onSelected(o),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
