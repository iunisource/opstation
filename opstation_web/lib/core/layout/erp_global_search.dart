import 'dart:async';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../theme/app_theme.dart';

/// Opens the global search overlay. [can] is the same route-permission check
/// the navigation menu uses, so a category only appears (and is only queried)
/// when the user is allowed to see it.
Future<void> showGlobalSearch(
  BuildContext context, {
  required String orgId,
  required bool Function(String route) can,
}) {
  return showDialog(
    context: context,
    barrierColor: Colors.black54,
    builder: (_) => _GlobalSearchDialog(orgId: orgId, can: can),
  );
}

class _Hit {
  final String title;
  final String? subtitle;
  final String route; // where tapping navigates
  final IconData icon;
  final String? why; // what matched inside the document (a line, a note, a name…)
  const _Hit(this.title, this.subtitle, this.route, this.icon, [this.why]);
}

class _Cat {
  final String label;
  final IconData icon;
  final List<String> permRoutes; // visible if ANY is permitted
  final Future<List<_Hit>> Function(String q, String nav) run;
  const _Cat(this.label, this.icon, this.permRoutes, this.run);
}

class _Doc {
  final String key, label;
  final IconData icon;
  final List<String> perm;
  final bool focus;
  const _Doc(this.key, this.label, this.icon, this.perm, this.focus);
}

class _GlobalSearchDialog extends StatefulWidget {
  final String orgId;
  final bool Function(String route) can;
  const _GlobalSearchDialog({required this.orgId, required this.can});

  @override
  State<_GlobalSearchDialog> createState() => _GlobalSearchDialogState();
}

class _GlobalSearchDialogState extends State<_GlobalSearchDialog> {
  final _ctrl = TextEditingController();
  Timer? _debounce;
  bool _loading = false;
  String _q = '';
  // results keyed by category label, in category order
  final List<MapEntry<_Cat, List<_Hit>>> _results = [];

  SupabaseClient get _c => Supabase.instance.client;

  late final List<_Cat> _cats = [
    // Tapping a product opens its LEDGER (movement history), preselected — the
    // most useful "what happened to this item" view. Falls back to the Products
    // screen if the user can't reach the ledger.
    _Cat('Products', Icons.inventory_2_outlined, const ['/erp/inventory-ledger', '/erp/products'], (q, nav) async {
      final r = await _c.from('products').select('id,name,sku').eq('org_id', widget.orgId)
          .or('name.ilike.%$q%,sku.ilike.%$q%').limit(6);
      return (r as List).map((e) => _Hit(
        (e['name'] ?? '').toString(),
        (e['sku'] ?? '').toString().isEmpty ? null : 'SKU ${e['sku']}',
        '$nav?focus=${e['id']}', Icons.inventory_2_outlined)).toList();
    }),
    _Cat('Customers', Icons.store_outlined, const ['/erp/customer-ledger', '/customers', '/erp/sales-invoices'], (q, nav) async {
      final r = await _c.from('customers').select('id,shop_name,code').eq('org_id', widget.orgId)
          .or('shop_name.ilike.%$q%,code.ilike.%$q%').limit(6);
      return (r as List).map((e) => _Hit(
        (e['shop_name'] ?? '').toString(),
        (e['code'] ?? '').toString().isEmpty ? null : (e['code']).toString(),
        '$nav?focus=${e['id']}', Icons.store_outlined)).toList();
    }),
    _Cat('Suppliers', Icons.local_shipping_outlined, const ['/erp/supplier-ledger', '/erp/suppliers'], (q, nav) async {
      final r = await _c.from('suppliers').select('id,name').eq('org_id', widget.orgId)
          .ilike('name', '%$q%').limit(6);
      return (r as List).map((e) => _Hit((e['name'] ?? '').toString(), null, '$nav?focus=${e['id']}', Icons.local_shipping_outlined)).toList();
    }),
  ];

  /// Old voucher-number-only search. Used only if the new server search is not installed yet.
  late final List<_Cat> _legacy = [
    _Cat('Sales Invoices', Icons.receipt_outlined, const ['/erp/sales-invoices'], (q, nav) async {
      final r = await _c.from('sales_invoices').select('id,voucher_number,voucher_date,grand_total')
          .eq('org_id', widget.orgId).ilike('voucher_number', '%$q%')
          .order('voucher_date', ascending: false).limit(6);
      return (r as List).map((e) => _Hit(
        (e['voucher_number'] ?? '').toString(),
        [if (e['voucher_date'] != null) e['voucher_date'].toString(),
         if (e['grand_total'] != null) 'Rs ${e['grand_total']}'].join('  •  '),
        '$nav?focus=${e['id']}', Icons.receipt_outlined)).toList();
    }),
    _Cat('Purchase Invoices', Icons.receipt_long_outlined, const ['/erp/purchase-invoices'], (q, nav) async {
      final r = await _c.from('purchase_invoices').select('id,voucher_number,voucher_date')
          .eq('org_id', widget.orgId).ilike('voucher_number', '%$q%')
          .order('voucher_date', ascending: false).limit(6);
      return (r as List).map((e) => _Hit(
        (e['voucher_number'] ?? '').toString(),
        e['voucher_date']?.toString(), '$nav?focus=${e['id']}', Icons.receipt_long_outlined)).toList();
    }),
    _voucherCat('Sales Orders', Icons.request_quote_outlined, '/erp/sales', 'sales_orders'),
    _voucherCat('Delivery Orders', Icons.local_shipping_outlined, '/erp/delivery-orders', 'delivery_orders'),
    _voucherCat('Purchase Orders', Icons.shopping_cart_outlined, '/erp/purchase', 'purchase_orders'),
    _voucherCat('GRNs', Icons.move_to_inbox_outlined, '/erp/grn', 'purchase_grns'),
    _voucherCat('Purchase Returns', Icons.assignment_return_outlined, '/erp/purchase-return-vouchers', 'purchase_return_invoices'),
    _voucherCat('Stock Transfers', Icons.swap_horiz_outlined, '/erp/stock-transfers', 'stock_transfers', dateCol: 'transfer_date'),
    _voucherCat('Production', Icons.precision_manufacturing_outlined, '/manufacturing/production-voucher', 'production_vouchers'),
  ];

  /// Voucher categories all share the same shape: match voucher_number, newest
  /// first, deep-link with ?focus=<id>.
  _Cat _voucherCat(String label, IconData icon, String route, String table,
      {String dateCol = 'voucher_date'}) {
    return _Cat(label, icon, [route], (q, nav) async {
      final r = await _c.from(table).select('id,voucher_number,$dateCol')
          .eq('org_id', widget.orgId).ilike('voucher_number', '%$q%')
          .order(dateCol, ascending: false).limit(6);
      return (r as List).map((e) => _Hit(
        (e['voucher_number'] ?? '').toString(),
        e[dateCol]?.toString(), '$nav?focus=${e['id']}', icon)).toList();
    });
  }


  /// Documents searched INSIDE (lines, notes, references, amounts, party names) by the server function
  /// global_search. [focus] = the screen can open a specific record from ?focus=<id>.
  late final List<_Doc> _docs = [
    _Doc('sales_invoices', 'Sales Invoices', Icons.receipt_outlined, const ['/erp/sales-invoices'], true),
    _Doc('purchase_invoices', 'Purchase Invoices', Icons.receipt_long_outlined, const ['/erp/purchase-invoices'], true),
    _Doc('sales_orders', 'Sales Orders', Icons.request_quote_outlined, const ['/erp/sales'], true),
    _Doc('delivery_orders', 'Delivery Orders', Icons.local_shipping_outlined, const ['/erp/delivery-orders'], true),
    _Doc('purchase_orders', 'Purchase Orders', Icons.shopping_cart_outlined, const ['/erp/purchase'], true),
    _Doc('purchase_grns', 'GRNs', Icons.move_to_inbox_outlined, const ['/erp/grn'], true),
    _Doc('purchase_return_invoices', 'Purchase Returns', Icons.assignment_return_outlined, const ['/erp/purchase-return-vouchers'], true),
    _Doc('sales_return_invoices', 'Sales Returns', Icons.assignment_return_outlined, const ['/erp/sales-return-invoices'], true),
    _Doc('stock_transfers', 'Stock Transfers', Icons.swap_horiz_outlined, const ['/erp/stock-transfers'], true),
    _Doc('production_vouchers', 'Production', Icons.precision_manufacturing_outlined, const ['/manufacturing/production-voucher'], true),
    _Doc('journal_entries', 'Journal Vouchers', Icons.menu_book_outlined, const ['/financials/journal-vouchers'], true),
    _Doc('payment_advices', 'Payment Advices', Icons.payments_outlined, const ['/financials/payment-advice'], true),
    _Doc('cpv_vouchers', 'Payment Vouchers', Icons.north_east, const ['/erp/payment-vouchers'], false),
    _Doc('crv_vouchers', 'Receipt Vouchers', Icons.south_west, const ['/erp/receipt-vouchers'], false),
    _Doc('quotations', 'Quotations', Icons.description_outlined, const ['/erp/quotation'], false),
    _Doc('field_orders', 'Field Orders', Icons.assignment_outlined, const ['/erp/field-orders'], true),
  ];

  Future<List<MapEntry<_Cat, List<_Hit>>>> _searchDocs(String q) async {
    final act = _docs.where((d) => d.perm.any(widget.can)).toList();
    if (act.isEmpty) return [];
    try {
      final rows = await _c.rpc('global_search', params: {
        'p_org': widget.orgId, 'p_q': q, 'p_cats': act.map((d) => d.key).toList(),
      }) as List;
      final out = <MapEntry<_Cat, List<_Hit>>>[];
      for (final d in act) {
        final mine = rows.where((r) => r['cat'] == d.key).toList();
        if (mine.isEmpty) continue;
        final nav = d.perm.firstWhere(widget.can, orElse: () => d.perm.first);
        out.add(MapEntry(
          _Cat(d.label, d.icon, d.perm, (_, __) async => <_Hit>[]),
          mine.map((r) => _Hit(
            (r['title'] ?? '').toString(),
            (r['subtitle'] ?? '').toString(),
            d.focus ? '$nav?focus=${r['id']}' : nav,
            d.icon,
            (r['why'] ?? '').toString())).toList()));
      }
      return out;
    } catch (_) {
      // server search not installed yet: fall back to matching the voucher number only
      final act2 = _legacy.where((c) => c.permRoutes.any(widget.can)).toList();
      final lists = await Future.wait(act2.map((c) async {
        try { return await c.run(q, _navFor(c)); } catch (_) { return <_Hit>[]; }
      }));
      return [for (var i = 0; i < act2.length; i++) if (lists[i].isNotEmpty) MapEntry(act2[i], lists[i])];
    }
  }

  String _navFor(_Cat cat) => cat.permRoutes.firstWhere(widget.can, orElse: () => cat.permRoutes.first);

  void _onChanged(String raw) {
    _debounce?.cancel();
    final q = raw.replaceAll(RegExp(r'[%,()]'), ' ').trim();
    // Short wait so fast typists don't fire a search per letter; a repeat of an earlier query is instant.
    _debounce = Timer(Duration(milliseconds: _cache.containsKey(q) ? 0 : 140), () => _search(q));
  }

  int _gen = 0;
  final Map<String, List<MapEntry<_Cat, List<_Hit>>>> _cache = {};

  Future<void> _search(String q) async {
    final gen = ++_gen;
    setState(() { _q = q; });
    if (q.length < 2) { setState(() { _results.clear(); _loading = false; }); return; }
    final cached = _cache[q];
    if (cached != null) { setState(() { _results..clear()..addAll(cached); _loading = false; }); return; }
    setState(() => _loading = true);

    final active = _cats.where((c) => c.permRoutes.any(widget.can)).toList();
    final quick = <int, List<_Hit>>{};
    var docHits = <MapEntry<_Cat, List<_Hit>>>[];
    var pending = active.length + 1;

    // Show whatever has arrived so far; the slow "search inside documents" part joins later.
    void publish() {
      if (!mounted || gen != _gen) return;
      final out = <MapEntry<_Cat, List<_Hit>>>[];
      for (var i = 0; i < active.length; i++) {
        final h = quick[i];
        if (h != null && h.isNotEmpty) out.add(MapEntry(active[i], h));
      }
      out.addAll(docHits);
      if (pending == 0) _cache[q] = out;
      setState(() { _results..clear()..addAll(out); _loading = pending > 0; });
    }

    for (var i = 0; i < active.length; i++) {
      final c = active[i];
      () async {
        try { quick[i] = await c.run(q, _navFor(c)); } catch (_) { quick[i] = <_Hit>[]; }
        pending--;
        publish();
      }();
    }
    () async {
      try { docHits = await _searchDocs(q); } catch (_) {}
      pending--;
      publish();
    }();
  }

  void _go(String route) { Navigator.of(context).pop(); context.go(route); }

  @override
  void dispose() { _debounce?.cancel(); _ctrl.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    final total = _results.fold<int>(0, (s, e) => s + e.value.length);
    return Dialog(
      alignment: Alignment.topCenter,
      insetPadding: const EdgeInsets.only(top: 80, left: 16, right: 16),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640, maxHeight: 560),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
            child: Row(children: [
              const Icon(Icons.search, size: 20, color: AppTheme.textSecondary),
              const SizedBox(width: 10),
              Expanded(child: TextField(
                controller: _ctrl, autofocus: true, onChanged: _onChanged,
                decoration: const InputDecoration(
                  border: InputBorder.none, isDense: true,
                  hintText: 'Search products, people, vouchers — numbers, items, notes, amounts…'),
                style: const TextStyle(fontSize: 15),
              )),
              if (_loading) const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
              IconButton(icon: const Icon(Icons.close, size: 18), onPressed: () => Navigator.of(context).pop()),
            ]),
          ),
          const Divider(height: 1),
          Flexible(child: _body(total)),
        ]),
      ),
    );
  }

  Widget _body(int total) {
    if (_q.length < 2) {
      return const Padding(padding: EdgeInsets.all(28),
        child: Text('Type at least 2 characters to search. Only the areas you have access to are searched.',
          style: TextStyle(color: AppTheme.textSecondary, fontSize: 13)));
    }
    if (!_loading && total == 0) {
      return Padding(padding: const EdgeInsets.all(28),
        child: Text('No matches for “$_q”.', style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13)));
    }
    return ListView(padding: const EdgeInsets.symmetric(vertical: 6), children: [
      for (final entry in _results) ...[
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
          child: Row(children: [
            Icon(entry.key.icon, size: 14, color: AppTheme.textSecondary),
            const SizedBox(width: 6),
            Text(entry.key.label.toUpperCase(),
              style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, letterSpacing: 0.5, color: AppTheme.textSecondary)),
          ]),
        ),
        for (final h in entry.value)
          InkWell(
            onTap: () => _go(h.route),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
              child: Row(children: [
                Icon(h.icon, size: 18, color: AppTheme.primary),
                const SizedBox(width: 12),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(h.title, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500), overflow: TextOverflow.ellipsis),
                  if (h.subtitle != null && h.subtitle!.isNotEmpty)
                    Text(h.subtitle!, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary), overflow: TextOverflow.ellipsis),
                  if (h.why != null && h.why!.isNotEmpty)
                    Text('Matched: ${h.why}', style: const TextStyle(fontSize: 12, color: AppTheme.primary), maxLines: 1, overflow: TextOverflow.ellipsis),
                ])),
                const Icon(Icons.north_east, size: 14, color: AppTheme.textSecondary),
              ]),
            ),
          ),
      ],
    ]);
  }
}
