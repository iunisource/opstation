import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/database/app_database.dart';
import 'offline_schemes.dart';

/// The Field ordering settings an admin sets in Admin Settings (or on the gear
/// of the web Field Orders screen). All are off unless an admin turns them on;
/// with all off the order screen is plain search / keypad / scan.
/// Read from the phone's copy of the org settings, so they work offline.
class FieldOrderSettings {
  final bool showStock;
  final String stockStyle; // 'level' | 'qty'
  final bool blockOutOfStock;
  final bool specGrids;
  final bool orderInPacks;
  final bool freePick;
  final bool repeatLast;
  final int repeatDays;

  const FieldOrderSettings({
    this.showStock = false,
    this.stockStyle = 'level',
    this.blockOutOfStock = false,
    this.specGrids = false,
    this.orderInPacks = false,
    this.freePick = false,
    this.repeatLast = false,
    this.repeatDays = 90,
  });

  static const kShowStock = 'org.field_show_stock';
  static const kStockStyle = 'org.field_stock_style';
  static const kBlockOutOfStock = 'org.field_block_out_of_stock';
  static const kSpecGrids = 'org.field_spec_grids';
  static const kOrderInPacks = 'org.field_order_in_packs';
  static const kFreePick = 'org.field_free_pick';
  static const kRepeatLast = 'org.field_repeat_last';
  static const kRepeatDays = 'org.field_repeat_days';
  static const keys = [
    kShowStock, kStockStyle, kBlockOutOfStock, kSpecGrids,
    kOrderInPacks, kFreePick, kRepeatLast, kRepeatDays,
  ];

  static Future<FieldOrderSettings> load(AppDatabase db) async {
    Future<String> v(String k) async {
      try {
        return ((await db.getConfig(k)) ?? '').trim();
      } catch (_) {
        return '';
      }
    }

    final style = await v(kStockStyle);
    final days = int.tryParse(await v(kRepeatDays)) ?? 90;
    return FieldOrderSettings(
      showStock: await v(kShowStock) == 'true',
      stockStyle: style == 'qty' ? 'qty' : 'level',
      blockOutOfStock: await v(kBlockOutOfStock) == 'true',
      specGrids: await v(kSpecGrids) == 'true',
      orderInPacks: await v(kOrderInPacks) == 'true',
      freePick: await v(kFreePick) == 'true',
      repeatLast: await v(kRepeatLast) == 'true',
      repeatDays: days <= 0 ? 90 : days,
    );
  }
}

/// Fills the phone's copy of everything the order screen needs beyond the
/// basic catalog: pack size / pack name / barcode / spec-grid place per
/// product, spec grids, stock, master pack barcodes, the Field ordering
/// settings and each shop's last order. Every part is fetched on its own and
/// fails silently, so a server without SQL 505 (or no signal) changes nothing.
class FieldOrderingCache {
  FieldOrderingCache._();

  static SupabaseClient get _c => Supabase.instance.client;

  static Future<List<Map<String, dynamic>>> _paged(
      String columns, String orgId) async {
    final out = <Map<String, dynamic>>[];
    const pageSize = 1000;
    var offset = 0;
    while (true) {
      final page = await _c
          .from('products')
          .select(columns)
          .eq('org_id', orgId)
          .order('id')
          .range(offset, offset + pageSize - 1);
      out.addAll(List<Map<String, dynamic>>.from(page));
      if (page.length < pageSize) break;
      offset += pageSize;
    }
    return out;
  }

  static DateTime _extrasAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// [refreshCatalogExtras] at most every 30 minutes (the order screen calls
  /// this when it opens with signal). True when it ran.
  static Future<bool> refreshCatalogExtrasIfStale(AppDatabase db, String orgId) async {
    if (DateTime.now().difference(_extrasAt) < const Duration(minutes: 10)) return false;
    await refreshCatalogExtras(db, orgId);
    return true;
  }

  /// Settings, product extras, spec grids, stock and pack barcodes. Never throws.
  static Future<void> refreshCatalogExtras(AppDatabase db, String orgId) async {
    if (orgId.isEmpty) return;
    _extrasAt = DateTime.now();
    await _settings(db, orgId);
    await _productBasics(db, orgId);
    await _productGridPlaces(db, orgId);
    await _specFamilies(db, orgId);
    await _stock(db, orgId);
    await _packBarcodes(db, orgId);
    await OfflineSchemes.refresh(db, orgId);
  }

  static Future<void> _settings(AppDatabase db, String orgId) async {
    try {
      final rows = await _c
          .from('app_config')
          .select('key, value')
          .eq('org_id', orgId)
          .inFilter('key', FieldOrderSettings.keys);
      final got = <String, String>{};
      for (final r in rows as List) {
        got['${r['key']}'] = r['value'] == null ? '' : '${r['value']}';
      }
      for (final k in FieldOrderSettings.keys) {
        final v = got[k];
        if (v == null) {
          // Removed on the server = back to off.
          await db.deleteConfig(k);
        } else if ((await db.getConfig(k)) != v) {
          await db.setConfig(k, v);
        }
      }
    } catch (_) {}
  }

  /// Columns that already exist on products (barcode, pieces per pack).
  static Future<void> _productBasics(AppDatabase db, String orgId) async {
    try {
      final rows = await _paged('id, barcode, units_per_carton', orgId);
      await db.batch((b) {
        for (final r in rows) {
          final id = r['id'] as String?;
          if (id == null) continue;
          final bc = (r['barcode'] as String?)?.trim();
          b.update(
            db.catalogProducts,
            CatalogProductsCompanion(
              barcode: Value(bc == null || bc.isEmpty ? null : bc),
              unitsPerCarton: Value((r['units_per_carton'] as num?)?.toInt()),
            ),
            where: (t) => t.id.equals(id),
          );
        }
      });
    } catch (_) {}
  }

  /// Columns added by SQL 505 (pack name, spec grid place). Fetched apart so
  /// the main catalog query never depends on them.
  static Future<void> _productGridPlaces(AppDatabase db, String orgId) async {
    try {
      final rows = await _paged(
          'id, org_id, name, sku, selling_price, base_uom_id, product_sub_group, is_active, updated_at, '
          'pack_name, spec_family_id, spec_row, spec_col',
          orgId);
      // Products created on the web after the last full sign-in pull are not
      // on the phone yet: add the ones that belong to a spec grid, or their
      // row would never show on the order screen.
      final have = {
        for (final p in await (db.selectOnly(db.catalogProducts)..addColumns([db.catalogProducts.id])).get())
          p.read(db.catalogProducts.id),
      };
      await db.batch((b) {
        for (final r in rows) {
          final id = r['id'] as String?;
          if (id == null || have.contains(id)) continue;
          if (((r['spec_family_id'] as String?) ?? '').trim().isEmpty) continue;
          b.insert(
            db.catalogProducts,
            CatalogProductsCompanion(
              id: Value(id),
              orgId: Value(r['org_id'] as String? ?? orgId),
              name: Value(r['name'] as String? ?? ''),
              sku: Value(r['sku'] as String?),
              sellingPrice: Value((r['selling_price'] as num?)?.toDouble() ?? 0),
              baseUomId: Value(r['base_uom_id'] as String?),
              productSubGroup: Value(r['product_sub_group'] as String?),
              isActive: Value(r['is_active'] as bool? ?? true),
              updatedAt: Value(DateTime.tryParse('${r['updated_at'] ?? ''}')),
              syncStatus: const Value('synced'),
            ),
            mode: InsertMode.insertOrIgnore,
          );
        }
      });
      String? t(dynamic v) {
        final s = (v as String?)?.trim();
        return s == null || s.isEmpty ? null : s;
      }

      await db.batch((b) {
        for (final r in rows) {
          final id = r['id'] as String?;
          if (id == null) continue;
          b.update(
            db.catalogProducts,
            CatalogProductsCompanion(
              packName: Value(t(r['pack_name'])),
              specFamilyId: Value(t(r['spec_family_id'])),
              specRow: Value(t(r['spec_row'])),
              specCol: Value(t(r['spec_col'])),
            ),
            where: (x) => x.id.equals(id),
          );
        }
      });
    } catch (_) {}
  }

  static Future<void> _specFamilies(AppDatabase db, String orgId) async {
    try {
      final rows = await _c
          .from('spec_families')
          .select('id, org_id, name, rows_label, cols_label, row_order, col_order, is_active')
          .eq('org_id', orgId);
      final list = List<Map<String, dynamic>>.from(rows as List);
      await db.transaction(() async {
        await (db.delete(db.specFamilies)..where((f) => f.orgId.equals(orgId))).go();
        for (final r in list) {
          await db.into(db.specFamilies).insertOnConflictUpdate(SpecFamiliesCompanion(
                id: Value(r['id'] as String),
                orgId: Value(orgId),
                name: Value((r['name'] as String?) ?? ''),
                rowsLabel: Value((r['rows_label'] as String?) ?? 'Size'),
                colsLabel: Value((r['cols_label'] as String?) ?? 'Type'),
                rowOrderJson: Value(jsonEncode([for (final x in (r['row_order'] as List? ?? const [])) '$x'])),
                colOrderJson: Value(jsonEncode([for (final x in (r['col_order'] as List? ?? const [])) '$x'])),
                isActive: Value(r['is_active'] as bool? ?? true),
              ));
        }
      });
    } catch (_) {}
  }

  static Future<void> _stock(AppDatabase db, String orgId) async {
    try {
      final rows = await _c.rpc('field_stock', params: {'p_org': orgId});
      final list = List<Map<String, dynamic>>.from(rows as List);
      final now = DateTime.now();
      await db.transaction(() async {
        await (db.delete(db.fieldStock)..where((s) => s.orgId.equals(orgId))).go();
        for (final r in list) {
          final pid = r['product_id'];
          if (pid == null) continue;
          await db.into(db.fieldStock).insertOnConflictUpdate(FieldStockCompanion(
                productId: Value('$pid'),
                orgId: Value(orgId),
                qty: Value((r['qty'] as num?)?.toDouble() ?? 0),
                updatedAt: Value(now),
              ));
        }
      });
    } catch (_) {}
  }

  static Future<void> _packBarcodes(AppDatabase db, String orgId) async {
    try {
      final rows = await _c.rpc('field_pack_barcodes', params: {'p_org': orgId});
      final list = List<Map<String, dynamic>>.from(rows as List);
      await db.transaction(() async {
        await (db.delete(db.fieldPackBarcodes)..where((s) => s.orgId.equals(orgId))).go();
        for (final r in list) {
          final pid = r['product_id'];
          final bc = '${r['barcode'] ?? ''}'.trim();
          if (pid == null || bc.isEmpty) continue;
          await db.into(db.fieldPackBarcodes).insertOnConflictUpdate(FieldPackBarcodesCompanion(
                productId: Value('$pid'),
                orgId: Value(orgId),
                barcode: Value(bc),
              ));
        }
      });
    } catch (_) {}
  }

  static String _lastSig = '';
  static DateTime _lastAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Each shop's last order, for the shops on the salesperson's routes. Only
  /// when "Show the shop's last order" is on. At most every 30 minutes for the
  /// same shops unless [force]. Never throws.
  static Future<void> refreshLastOrders(
    AppDatabase db,
    String orgId,
    List<String> customerIds, {
    bool force = false,
  }) async {
    try {
      if (orgId.isEmpty || customerIds.isEmpty) return;
      final s = await FieldOrderSettings.load(db);
      if (!s.repeatLast) return;
      final ids = customerIds.toSet().toList()..sort();
      final sig = '$orgId|${s.repeatDays}|${ids.join(',')}';
      if (!force &&
          sig == _lastSig &&
          DateTime.now().difference(_lastAt) < const Duration(minutes: 30)) {
        return;
      }
      for (var i = 0; i < ids.length; i += 200) {
        final chunk = ids.sublist(i, i + 200 > ids.length ? ids.length : i + 200);
        final rows = await _c.rpc('field_last_orders', params: {
          'p_org': orgId,
          'p_customers': chunk,
          'p_days': s.repeatDays,
        });
        final list = List<Map<String, dynamic>>.from(rows as List);
        final now = DateTime.now();
        await db.transaction(() async {
          // Shops with nothing in the window lose their old copy.
          await (db.delete(db.fieldLastOrders)..where((r) => r.customerId.isIn(chunk))).go();
          for (final r in list) {
            final cid = r['customer_id'];
            if (cid == null) continue;
            final lines = [
              for (final l in (r['lines'] as List? ?? const []))
                if (l is Map && l['product_id'] != null)
                  {'product_id': '${l['product_id']}', 'qty': (l['qty'] as num?)?.toDouble() ?? 0},
            ];
            await db.into(db.fieldLastOrders).insertOnConflictUpdate(FieldLastOrdersCompanion(
                  customerId: Value('$cid'),
                  orgId: Value(orgId),
                  invoiceId: Value(r['invoice_id'] == null ? null : '${r['invoice_id']}'),
                  invoiceDate: Value(DateTime.tryParse('${r['invoice_date'] ?? ''}')),
                  linesJson: Value(jsonEncode(lines)),
                  fetchedAt: Value(now),
                ));
          }
        });
      }
      if (!force) {
        _lastSig = sig;
        _lastAt = DateTime.now();
      }
    } catch (_) {}
  }
}
