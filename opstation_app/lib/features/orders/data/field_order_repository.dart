import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/app_database.dart';
import '../../../core/database/app_database_provider.dart';
import '../../auth/providers/auth_controller.dart';

/// A line being captured in the order modal (in-memory before save).
class OrderLineInput {
  final String productId;
  final String name;
  final String? uomId;
  final double qty;
  final double price;
  const OrderLineInput({
    required this.productId,
    required this.name,
    required this.uomId,
    required this.qty,
    required this.price,
  });
}

/// Offline-first field-order capture + local catalog reads.
///
/// Save path is single-path local-then-sync: write parent + items to Drift as
/// `pending`, then the caller kicks `flushPending()` — online it drains in
/// milliseconds, offline it waits for reconnect. Mirrors the visit/customer
/// pattern so orders ride the existing sync engine.
class FieldOrderRepository {
  final AppDatabase _db;
  final String? _orgId;
  FieldOrderRepository(this._db, {String? orgId}) : _orgId = orgId;

  // ---- Local catalog reads (for the live searches) ----------------------

  /// Active customers, optionally filtered by a query on shop name or code.
  Future<List<CustomersData>> searchCustomers(String query) async {
    final q = _db.select(_db.customers)..where((c) => c.isActive.equals(true));
    if (_orgId != null) {
      q.where((c) => c.orgId.isNull() | c.orgId.equals(_orgId!));
    }
    final rows = await q.get();
    final ql = query.trim().toLowerCase();
    final filtered = ql.isEmpty
        ? rows
        : rows
            .where((c) =>
                c.shopName.toLowerCase().contains(ql) ||
                (c.code.toLowerCase().contains(ql)))
            .toList();
    filtered.sort((a, b) => a.shopName.compareTo(b.shopName));
    return filtered;
  }

  /// One catalog product by id (the launch product), from the local copy.
  Future<CatalogProductRow?> productById(String id) async {
    final q = _db.select(_db.catalogProducts)..where((p) => p.id.equals(id));
    final rows = await q.get();
    return rows.isEmpty ? null : rows.first;
  }

  /// Distinct brand names (product_sub_group) from active catalog products.
  Future<List<String>> searchBrands(String query) async {
    final q = _db.select(_db.catalogProducts)
      ..where((p) => p.isActive.equals(true));
    if (_orgId != null) q.where((p) => p.orgId.equals(_orgId!));
    final rows = await q.get();
    final ql = query.trim().toLowerCase();
    final brands = <String>{};
    for (final p in rows) {
      final b = p.productSubGroup;
      if (b == null || b.isEmpty) continue;
      if (ql.isEmpty || b.toLowerCase().contains(ql)) brands.add(b);
    }
    final out = brands.toList()..sort();
    return out;
  }

  /// Active products within a brand, filtered live on name + sku.
  Future<List<CatalogProductRow>> searchProducts({
    required String brand,
    required String query,
  }) async {
    final q = _db.select(_db.catalogProducts)
      ..where((p) =>
          p.isActive.equals(true) & p.productSubGroup.equals(brand));
    if (_orgId != null) q.where((p) => p.orgId.equals(_orgId!));
    final rows = await q.get();
    final ql = query.trim().toLowerCase();
    final filtered = ql.isEmpty
        ? rows
        : rows
            .where((p) =>
                p.name.toLowerCase().contains(ql) ||
                ((p.sku ?? '').toLowerCase().contains(ql)))
            .toList();
    filtered.sort((a, b) => a.name.compareTo(b.name));
    return filtered;
  }

  // ---- Order screen data (all from the phone's copy) ---------------------

  /// Every active product of the org (the order screen searches in memory).
  Future<List<CatalogProductRow>> allActiveProducts() async {
    final q = _db.select(_db.catalogProducts)..where((p) => p.isActive.equals(true));
    final org = _orgId;
    if (org != null) q.where((p) => p.orgId.equals(org));
    final rows = await q.get();
    rows.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return rows;
  }

  Future<List<SpecFamilyRow>> specFamilies() async {
    final q = _db.select(_db.specFamilies)..where((f) => f.isActive.equals(true));
    final org = _orgId;
    if (org != null) q.where((f) => f.orgId.equals(org));
    return q.get();
  }

  /// product id -> pieces in stock. Empty when stock was never fetched.
  Future<Map<String, double>> stock() async {
    final q = _db.select(_db.fieldStock);
    final org = _orgId;
    if (org != null) q.where((s) => s.orgId.equals(org));
    return {for (final r in await q.get()) r.productId: r.qty};
  }

  /// master pack barcode -> product id.
  Future<Map<String, String>> packBarcodes() async {
    final q = _db.select(_db.fieldPackBarcodes);
    final org = _orgId;
    if (org != null) q.where((s) => s.orgId.equals(org));
    return {for (final r in await q.get()) r.barcode.trim().toLowerCase(): r.productId};
  }

  /// This shop's last order from the phone's copy, or null.
  Future<FieldLastOrderRow?> lastOrder(String customerId) async {
    final q = _db.select(_db.fieldLastOrders)..where((r) => r.customerId.equals(customerId));
    final rows = await q.get();
    return rows.isEmpty ? null : rows.first;
  }

  // ---- Save (single-path local-then-sync) -------------------------------

  /// Writes the order + items to local Drift as `pending`. Returns the order
  /// id. Caller kicks the sync afterwards. Uses the same id scheme as the
  /// online path (`fo_<micros>` / `foi_<micros>_<i>`) so pushed rows are
  /// indistinguishable from online-created ones.
  Future<String> createLocal({
    required String customerId,
    required String salespersonId,
    required List<OrderLineInput> lines,
    String? notes,
    List<Map<String, dynamic>>? freeItems,
  }) async {
    final now = DateTime.now().microsecondsSinceEpoch;
    final foId = 'fo_$now';
    await _db.transaction(() async {
      await _db.into(_db.fieldOrders).insert(FieldOrdersCompanion(
            id: Value(foId),
            orgId: Value(_orgId ?? ''),
            customerId: Value(customerId),
            salespersonId: Value(salespersonId),
            status: const Value('submitted'),
            notes: Value(notes),
            freeItemsJson: Value(
                freeItems == null || freeItems.isEmpty ? null : jsonEncode(freeItems)),
            createdAt: Value(DateTime.now()),
            syncStatus: const Value('pending'),
          ));
      var i = 0;
      for (final l in lines) {
        await _db.into(_db.fieldOrderItems).insert(FieldOrderItemsCompanion(
              id: Value('foi_${now}_${i++}'),
              fieldOrderId: Value(foId),
              productId: Value(l.productId),
              uomId: Value(l.uomId),
              quantity: Value(l.qty),
              priceAtSubmit: Value(l.price),
              syncStatus: const Value('pending'),
            ));
      }
    });
    return foId;
  }
}

final fieldOrderRepositoryProvider = Provider<FieldOrderRepository>((ref) {
  final db = ref.watch(appDatabaseProvider);
  final orgId = ref.watch(orgIdProvider);
  return FieldOrderRepository(db, orgId: orgId);
});

/// How many orders this salesperson has placed for a customer since [since]
/// (e.g. the start of the current route). Reads the phone's own copy, so it
/// updates the moment an order is saved — online or offline.
Stream<int> _ordersSince(AppDatabase db, String customerId, String salespersonId, DateTime since) {
  final q = db.select(db.fieldOrders)
    ..where((o) =>
        o.customerId.equals(customerId) &
        o.salespersonId.equals(salespersonId) &
        o.createdAt.isBiggerOrEqualValue(since));
  return q.watch().map((rows) => rows.length);
}

/// Key: "customerId|salespersonId|sinceMillis".
final fieldOrderCountProvider = StreamProvider.autoDispose.family<int, String>((ref, key) {
  final parts = key.split('|');
  if (parts.length != 3) return Stream.value(0);
  final since = DateTime.fromMillisecondsSinceEpoch(int.tryParse(parts[2]) ?? 0);
  return _ordersSince(ref.watch(appDatabaseProvider), parts[0], parts[1], since);
});
