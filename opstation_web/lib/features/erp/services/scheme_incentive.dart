import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Which order / invoice lines a scheme touched, and whether the scheme says its lines
/// do not count toward dealer incentive (schemes.excl_incentive, SQL 533).
class SchemeScope {
  final bool excl;
  final bool allProducts;
  final double buyQty; // FOC: the quantity that triggers the offer
  final Set<String> productIds; // scheme_products
  final Map<String, double> comboMin; // combo: product -> min qty
  const SchemeScope(this.excl, this.allProducts, this.buyQty, this.productIds, this.comboMin);

  /// Does a normal (non-FOC) line with this product and quantity qualify for a FOC / combo scheme?
  bool qualifiesFoc(String type, String? productId, double qty) {
    if (productId == null) return false;
    if (type == 'combo') {
      final m = comboMin[productId];
      return m != null && qty >= m;
    }
    final inScope = allProducts || productIds.contains(productId);
    return inScope && qty >= (buyQty > 0 ? buyQty : 0.0001);
  }
}

Future<SchemeScope> loadSchemeScope(String schemeId) async {
  final c = Supabase.instance.client;
  var excl = false, allP = true;
  var buy = 0.0;
  final prods = <String>{};
  final combo = <String, double>{};
  try {
    final h = await c.from('schemes').select('excl_incentive, all_products, foc_buy_qty').eq('id', schemeId).maybeSingle();
    if (h != null) {
      excl = h['excl_incentive'] == true;
      allP = h['all_products'] != false;
      buy = (h['foc_buy_qty'] as num?)?.toDouble() ?? 0;
    }
    if (excl) {
      final p = await c.from('scheme_products').select('product_id').eq('scheme_id', schemeId);
      for (final r in p as List) { prods.add('${r['product_id']}'); }
      final k = await c.from('scheme_combo_items').select('product_id, min_qty').eq('scheme_id', schemeId);
      for (final r in k as List) { combo['${r['product_id']}'] = (r['min_qty'] as num?)?.toDouble() ?? 1; }
    }
  } catch (_) {/* column not there yet: the scheme simply does not exclude */}
  return SchemeScope(excl, allP, buy, prods, combo);
}

/// Label shown on lines of a customer who gets the incentive instantly on the invoice.
const kInstantIncentiveLabel = 'Instant incentive customer';

/// Is this customer marked "Instant incentive customer" (Customer 360, Price List tab)?
/// Such customers are not eligible for the month-end incentive.
Future<bool> isInstantIncentiveCustomer(String? customerId) async {
  if (customerId == null || customerId.isEmpty) return false;
  try {
    final r = await Supabase.instance.client.from('customer_incentive_prefs')
        .select('instant_incentive').eq('customer_id', customerId).maybeSingle();
    return r?['instant_incentive'] == true;
  } catch (_) {
    return false; // table not there yet (SQL 535)
  }
}

/// Tag lines of a scheme that is flagged "not for dealer incentive".
Future<void> tagSchemeLines(String table, List<String> lineIds, String schemeId, String schemeName) async {
  if (lineIds.isEmpty) return;
  try {
    await Supabase.instance.client.from(table)
        .update({'scheme_id': schemeId, 'scheme_name': schemeName, 'incentive_excluded': true}).inFilter('id', lineIds);
  } catch (_) {}
}

/// FOC lines of a scheme (free goods) are tagged by product, because their ids are new.
Future<void> tagSchemeFocLines(String table, String parentCol, String parentId, List<String> productIds, String schemeId, String schemeName) async {
  if (productIds.isEmpty) return;
  try {
    await Supabase.instance.client.from(table)
        .update({'scheme_id': schemeId, 'scheme_name': schemeName, 'incentive_excluded': true})
        .eq(parentCol, parentId).eq('is_foc', true).inFilter('product_id', productIds);
  } catch (_) {}
}

Future<void> clearSchemeTags(String table, String parentCol, String parentId, String schemeId) async {
  try {
    await Supabase.instance.client.from(table)
        .update({'scheme_id': null, 'scheme_name': null, 'incentive_excluded': false})
        .eq(parentCol, parentId).eq('scheme_id', schemeId);
  } catch (_) {}
}

/// Badge under a product name on every line: "Incentive Eligible: Yes" or
/// "Incentive Eligible: No · <scheme>" (the line got a scheme flagged to skip dealer incentive).
Widget? schemeTagChip(Map<String, dynamic> item) {
  final excluded = item['incentive_excluded'] == true;
  final name = (item['scheme_name'] as String?) ?? 'Scheme';
  final fg = excluded ? const Color(0xFF92400E) : const Color(0xFF166534);
  final bg = excluded ? const Color(0xFFFEF3C7) : const Color(0xFFDCFCE7);
  return Padding(
    padding: const EdgeInsets.only(top: 3),
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(4)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(excluded ? Icons.cancel_outlined : Icons.check_circle_outline, size: 11, color: fg),
        const SizedBox(width: 4),
        Flexible(
          child: Text(excluded ? 'Incentive Eligible: No · $name' : 'Incentive Eligible: Yes',
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10.5, color: fg, fontWeight: FontWeight.w600)),
        ),
      ]),
    ),
  );
}

/// Eligible vs not-counted amounts on an invoice (FOC lines are zero value, so they add nothing).
Widget incentiveSummary(List<Map<String, dynamic>> items) {
  double eligible = 0, excluded = 0;
  for (final it in items) {
    final t = (it['line_total'] as num?)?.toDouble() ?? 0;
    if (it['incentive_excluded'] == true) { excluded += t; } else { eligible += t; }
  }
  final total = eligible + excluded;
  final pct = total <= 0 ? 0.0 : eligible / total;
  String f(double v) => v.round().toString().replaceAllMapped(RegExp(r'(\d)(?=(\d{3})+$)'), (m) => '${m[1]},');
  return Container(
    margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(color: const Color(0xFFF8FAFC), borderRadius: BorderRadius.circular(8), border: Border.all(color: const Color(0xFFE2E8F0))),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Text('Dealer incentive', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700)),
      const SizedBox(height: 6),
      Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
        const Text('Incentive Eligible', style: TextStyle(fontSize: 12.5)),
        Text(f(eligible), style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF166534))),
      ]),
      const SizedBox(height: 2),
      Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
        const Text('Not counted (scheme)', style: TextStyle(fontSize: 12.5)),
        Text(f(excluded), style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF92400E))),
      ]),
      const SizedBox(height: 8),
      ClipRRect(
        borderRadius: BorderRadius.circular(3),
        child: LinearProgressIndicator(value: pct, minHeight: 6, backgroundColor: const Color(0xFFFEF3C7), valueColor: const AlwaysStoppedAnimation(Color(0xFF16A34A))),
      ),
      const SizedBox(height: 4),
      Text('${(pct * 100).toStringAsFixed(1)}% of the invoice earns incentive', style: const TextStyle(fontSize: 11, color: Color(0xFF64748B))),
    ]),
  );
}
