import 'package:supabase_flutter/supabase_flutter.dart';

/// Optional "Master Pack Size" / "Master Pack Qty" columns on sales documents, chosen per branch
/// in Admin Settings (app_config '<cfgKey>' with the branch id; value = comma list of 'size', 'qty').
/// Pack size = pieces per master pack from the product profile (units_per_carton).
class PackInfo {
  final Set<String> cols;
  final Map<String, double> packOf;
  const PackInfo([this.cols = const {}, this.packOf = const {}]);
  static const none = PackInfo();

  bool get size => cols.contains('size');
  bool get qty => cols.contains('qty');
  bool get any => cols.isNotEmpty;
  int get extraFlex => (size ? 2 : 0) + (qty ? 2 : 0);

  static String _fmt(double v) {
    final s = v.toStringAsFixed(2);
    return s.contains('.') ? s.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '') : s;
  }

  double? packSizeOf(Object? productId) => packOf['$productId'];
  String sizeText(Object? productId) { final v = packOf['$productId']; return v == null ? '-' : _fmt(v); }
  double? packQtyOf(Object? productId, num? q) {
    final v = packOf['$productId'];
    if (v == null || q == null) return null;
    return (q.toDouble() / v * 100).round() / 100;
  }
  String qtyText(Object? productId, num? q) { final v = packQtyOf(productId, q); return v == null ? '-' : _fmt(v); }

  static Future<PackInfo> load({required String? orgId, required String? branchId, required String cfgKey, required Iterable<Object?> productIds}) async {
    try {
      if (orgId == null || branchId == null) return none;
      final db = Supabase.instance.client;
      final cfg = await db.from('app_config').select('value').eq('org_id', orgId).eq('key', cfgKey).eq('branch_id', branchId).maybeSingle();
      final cols = '${cfg?['value'] ?? ''}'.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
      if (cols.isEmpty) return none;
      final pids = <String>{for (final p in productIds) if (p != null) '$p'};
      final packs = <String, double>{};
      if (pids.isNotEmpty) {
        final pr = await db.from('products').select('id, units_per_carton').inFilter('id', pids.toList());
        for (final r in pr as List) {
          final u = (r['units_per_carton'] as num?)?.toDouble();
          if (u != null && u > 0) packs['${r['id']}'] = u;
        }
      }
      return PackInfo(cols, packs);
    } catch (_) {
      return none;
    }
  }
}
