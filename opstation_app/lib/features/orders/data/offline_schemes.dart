import 'dart:convert';
import 'dart:math' as math;

import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/database/app_database.dart';

/// Offers on the phone. The schemes are saved in the phone's settings store
/// whenever the phone has signal, and the order screen works out the offers
/// from that copy when there is none. Same rules as the server function
/// scheme_suggest (free goods, slab discounts, combos, promo prices, invoice
/// discount). With signal the server's answer is still the one shown.
class OfflineSchemes {
  static String _key(String org) => 'offline.schemes.$org';
  static String offersKey(String org) => 'offline.offers.$org';
  static SupabaseClient get _c => Supabase.instance.client;

  /// Saves the org's active schemes and offer list. Never throws; keeps the
  /// previous copy when anything fails.
  static Future<void> refresh(AppDatabase db, String orgId) async {
    if (orgId.isEmpty) return;
    try {
      final cfg = await _c
          .from('app_config')
          .select('value')
          .eq('org_id', orgId)
          .eq('key', 'org.schemes_enabled')
          .limit(1);
      final enabled = (cfg as List).isNotEmpty && '${cfg.first['value']}' == 'true';
      final rows = await _c
          .from('schemes')
          .select(
              '*, scheme_slabs(*), scheme_products(product_id), scheme_customers(customer_id), scheme_branches(branch_id), scheme_combo_items(product_id, min_qty), scheme_promo_prices(product_id, promo_price)')
          .eq('org_id', orgId)
          .eq('is_active', true);
      await db.setConfig(_key(orgId), jsonEncode({'enabled': enabled, 'schemes': rows, 'at': DateTime.now().toIso8601String()}));
    } catch (_) {}
    try {
      final res = await _c.rpc('org_active_offers', params: {'p_org': orgId});
      if (res is List) await db.setConfig(offersKey(orgId), jsonEncode(res));
    } catch (_) {}
  }

  /// The saved "all offers" list (Offers tab), or null when never saved.
  static Future<List<Map<String, dynamic>>?> savedOffers(AppDatabase db, String orgId) async {
    try {
      final raw = await db.getConfig(offersKey(orgId));
      if (raw == null) return null;
      return [for (final s in jsonDecode(raw) as List) Map<String, dynamic>.from(s as Map)];
    } catch (_) {
      return null;
    }
  }

  static double _n(dynamic v) => v is num ? v.toDouble() : (double.tryParse('${v ?? ''}') ?? 0);
  static double _r4(double v) => (v * 10000).round() / 10000;
  static double _r2(double v) => (v * 100).round() / 100;

  static DateTime? _date(dynamic v) {
    final d = DateTime.tryParse('${v ?? ''}');
    return d == null ? null : DateTime(d.year, d.month, d.day);
  }

  /// Offers for these lines ({product_id, qty, unit_price}), shaped like the
  /// server's scheme_suggest answer. Null when no copy is saved yet.
  static Future<List<Map<String, dynamic>>?> suggest(
    AppDatabase db, {
    required String orgId,
    required String? branchId,
    required String? customerId,
    required List<Map<String, dynamic>> lines,
    required String? Function(String productId) familyOf,
  }) async {
    final raw = await db.getConfig(_key(orgId));
    if (raw == null) return null;
    final Map<String, dynamic> saved;
    try {
      saved = Map<String, dynamic>.from(jsonDecode(raw) as Map);
    } catch (_) {
      return null;
    }
    if (saved['enabled'] != true || lines.isEmpty) return [];
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);

    final schemes = [for (final s in (saved['schemes'] as List? ?? const [])) Map<String, dynamic>.from(s as Map)];
    schemes.sort((a, b) {
      final p = _n(a['priority']).compareTo(_n(b['priority']));
      return p != 0 ? p : '${a['name'] ?? ''}'.compareTo('${b['name'] ?? ''}');
    });

    Set<String> ids(Map<String, dynamic> s, String list, String col) =>
        {for (final r in (s[list] as List? ?? const [])) '${(r as Map)[col]}'};

    final out = <Map<String, dynamic>>[];
    for (final s in schemes) {
      if (s['is_active'] == false) continue;
      final vf = _date(s['valid_from']);
      final vt = _date(s['valid_to']);
      if (vf != null && vf.isAfter(today)) continue;
      if (vt != null && vt.isBefore(today)) continue;
      final allBranches = s['all_branches'] == true;
      if (!allBranches && (branchId == null || !ids(s, 'scheme_branches', 'branch_id').contains(branchId))) continue;
      final allCustomers = s['all_customers'] == true;
      if (!allCustomers) {
        if (customerId == null) continue;
        if (!ids(s, 'scheme_customers', 'customer_id').contains(customerId)) continue;
      }
      final allProducts = s['all_products'] == true;
      final prodSet = allProducts ? const <String>{} : ids(s, 'scheme_products', 'product_id');
      bool qualifies(String pid) => allProducts || prodSet.contains(pid);

      final cfg = <String, dynamic>{
        'block_aging_days': s['block_aging_days'],
        'block_over_limit': s['block_over_limit'],
        'overridable': s['overridable'],
        'override_user_ids': '${s['override_user_ids'] ?? ''}',
      };
      Map<String, dynamic> base(String type) => {
            'scheme_id': s['id'],
            'name': s['name'],
            'type': type,
            'priority': s['priority'],
            'description': s['description'],
          };
      final type = '${s['scheme_type']}';

      if (type == 'foc') {
        final buy = _n(s['foc_buy_qty']);
        final free = _n(s['foc_free_qty']);
        final repeat = s['foc_repeat'] == true;
        final maxFree = s['foc_max_free_qty'] == null ? null : _n(s['foc_max_free_qty']);
        final freePid = s['foc_free_product_id'] as String?;
        final familyTotal = s['foc_family_total'] == true;
        final items = <Map<String, dynamic>>[];
        var total = 0.0;
        void book(String buyPid, double qty) {
          if (buy <= 0 || qty < buy) return;
          final units = repeat ? (qty / buy).floorToDouble() : 1.0;
          var f = units * free;
          if (maxFree != null) f = math.min(f, maxFree);
          if (f > 0) {
            items.add({'buy_product_id': buyPid, 'free_product_id': freePid ?? buyPid, 'free_qty': f});
            total += f;
          }
        }

        if (familyTotal && buy > 0) {
          final fam = <String, List<MapEntry<String, double>>>{};
          for (final l in lines) {
            final pid = '${l['product_id']}';
            final f = familyOf(pid);
            if (f == null || f.isEmpty || !qualifies(pid)) continue;
            (fam[f] ??= []).add(MapEntry(pid, _n(l['qty'])));
          }
          for (final g in fam.values) {
            final sum = g.fold<double>(0, (a, e) => a + e.value);
            final rep = ([...g]..sort((a, b) {
                  final c = b.value.compareTo(a.value);
                  return c != 0 ? c : a.key.compareTo(b.key);
                }))
                .first
                .key;
            book(rep, sum);
          }
        }
        for (final l in lines) {
          final pid = '${l['product_id']}';
          if (familyTotal && (familyOf(pid) ?? '').isNotEmpty) continue;
          if (qualifies(pid)) book(pid, _n(l['qty']));
        }
        if (total > 0) {
          out.add({
            ...base('foc'),
            'free_items': items,
            'free_total': total,
            'foc_shop_picks': s['foc_shop_picks'] == true,
            ...cfg,
          });
        }
      } else if (type == 'qty_slab') {
        final slabs = [for (final r in (s['scheme_slabs'] as List? ?? const [])) Map<String, dynamic>.from(r as Map)]
          ..sort((a, b) => _n(b['min_qty']).compareTo(_n(a['min_qty'])));
        final items = <Map<String, dynamic>>[];
        var total = 0.0;
        for (final l in lines) {
          final pid = '${l['product_id']}';
          if (!qualifies(pid)) continue;
          final qty = _n(l['qty']);
          final price = _n(l['unit_price']);
          Map<String, dynamic>? slab;
          for (final sl in slabs) {
            if (qty >= _n(sl['min_qty']) && (sl['max_qty'] == null || qty <= _n(sl['max_qty']))) {
              slab = sl;
              break;
            }
          }
          if (slab == null) continue;
          final value = _n(slab['discount_value']);
          double pct, ld;
          if (slab['discount_type'] == 'percent') {
            pct = value;
            ld = qty * price * value / 100.0;
          } else {
            ld = qty * value;
            pct = price > 0 ? math.min(value / price * 100.0, 100) : 0;
          }
          if (pct > 0) {
            items.add({
              'product_id': pid,
              'discount_type': slab['discount_type'],
              'discount_value': slab['discount_value'],
              'discount_percent': _r4(pct),
              'line_discount': _r4(ld),
            });
            total += ld;
          }
        }
        if (items.isNotEmpty) {
          out.add({...base('qty_slab'), 'discount_items': items, 'discount_total': _r4(total), ...cfg});
        }
      } else if (type == 'combo') {
        final combo = [for (final r in (s['scheme_combo_items'] as List? ?? const [])) Map<String, dynamic>.from(r as Map)];
        final ok = combo.isNotEmpty &&
            combo.every((ci) {
              final have = lines
                  .where((l) => '${l['product_id']}' == '${ci['product_id']}')
                  .fold<double>(0, (a, l) => a + _n(l['qty']));
              return have >= _n(ci['min_qty']);
            });
        if (ok) {
          final freePid = s['foc_free_product_id'] as String?;
          final freeQty = _n(s['foc_free_qty']);
          out.add({
            ...base('combo'),
            'free_items': (freePid != null && freeQty > 0)
                ? [
                    {'free_product_id': freePid, 'free_qty': s['foc_free_qty']}
                  ]
                : <Map<String, dynamic>>[],
            'free_text': '${s['free_text_reward'] ?? ''}',
            'free_total': freeQty,
            ...cfg,
          });
        }
      } else if (type == 'invoice_discount') {
        final subtotal = lines.fold<double>(0, (a, l) => a + _n(l['qty']) * _n(l['unit_price']));
        final value = _n(s['invoice_discount_value']);
        if (subtotal > 0 && subtotal >= _n(s['invoice_min_value']) && value > 0) {
          double pct, ld;
          if (s['invoice_discount_type'] == 'percent') {
            pct = value;
            ld = subtotal * pct / 100.0;
          } else {
            ld = math.min(value, subtotal);
            pct = ld / subtotal * 100.0;
          }
          if (ld > 0) {
            out.add({
              ...base('invoice_discount'),
              'invoice_percent': _r4(pct),
              'discount_total': _r4(ld),
              'subtotal': _r2(subtotal),
              ...cfg,
            });
          }
        }
      } else if (type == 'promo_price') {
        final promos = {
          for (final r in (s['scheme_promo_prices'] as List? ?? const [])) '${(r as Map)['product_id']}': r['promo_price'],
        };
        final items = <Map<String, dynamic>>[];
        for (final l in lines) {
          final pid = '${l['product_id']}';
          final promo = promos[pid];
          final price = _n(l['unit_price']);
          if (promo != null && (price <= 0 || _n(promo) < price)) {
            items.add({'product_id': pid, 'promo_price': promo, 'current_price': price});
          }
        }
        if (items.isNotEmpty) out.add({...base('promo_price'), 'promo_items': items, ...cfg});
      }
    }
    return out;
  }
}
