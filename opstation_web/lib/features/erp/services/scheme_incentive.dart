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

/// Small chip shown under a product name on a tagged line.
Widget? schemeTagChip(Map<String, dynamic> item) {
  if (item['incentive_excluded'] != true) return null;
  final name = (item['scheme_name'] as String?) ?? 'Scheme';
  return Padding(
    padding: const EdgeInsets.only(top: 3),
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(color: const Color(0xFFFEF3C7), borderRadius: BorderRadius.circular(4)),
      child: Text('$name · not counted for dealer incentive',
          style: const TextStyle(fontSize: 10.5, color: Color(0xFF92400E), fontWeight: FontWeight.w600)),
    ),
  );
}
