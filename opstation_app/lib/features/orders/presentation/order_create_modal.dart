import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/database/app_database.dart';
import '../../../core/database/app_database_provider.dart';
import '../../../core/sync/connectivity_service.dart';
import '../../../core/theme/app_colors.dart';
import '../../auth/providers/auth_controller.dart';
import '../../../core/sync/sync_controller.dart';
import '../../../core/services/sound_controller.dart';
import '../data/field_order_repository.dart';
import '../data/field_ordering_cache.dart';
import '../data/offline_schemes.dart';
import 'field_order_kit.dart';

/// Salesperson order entry. Opened two ways (both already wired in the app):
///  - home FAB:      OrderCreateModal.show(context)                      -> search customer
///  - customer tile: OrderCreateModal.show(context, customerId:…, …)     -> customer preset
/// Full-screen and offline first: search by any part of the name, browse by
/// brand (and spec grids when on), big-key quantity pad, barcode scan, then
/// Check order and submit a field order (status 'submitted') for admin review
/// on web. Saved on the phone first, sent when there is signal.
class OrderCreateModal {
  static Future<void> show(
    BuildContext context, {
    String? customerId,
    String? customerName,
    String? customerCode,
  }) {
    return Navigator.of(context).push(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => _OrderCreatePage(
        presetCustomerId: customerId,
        presetCustomerName: customerName,
        presetCustomerCode: customerCode,
      ),
    ));
  }
}

/// One spec grid as shown on the order screen.
class _Family {
  final SpecFamilyRow row;
  final List<String> rows;
  final List<String> cols;
  final Map<String, CatalogProductRow> cells; // 'row|col' -> product
  final String brand;
  const _Family(this.row, this.rows, this.cols, this.cells, this.brand);
  Iterable<CatalogProductRow> get products => cells.values;
}

/// A free-goods offer the current order reached (from scheme_suggest).
class _FreeOffer {
  final String schemeId;
  final String name;
  final int count;
  final List<(String, double)> items; // the office's default free products
  final List<CatalogProductRow> pickFrom; // same grid row, when the shop may pick
  const _FreeOffer(this.schemeId, this.name, this.count, this.items, this.pickFrom);
  bool get canPick => pickFrom.length >= 2 && count > 0;
}

class _OrderCreatePage extends ConsumerStatefulWidget {
  final String? presetCustomerId, presetCustomerName, presetCustomerCode;
  const _OrderCreatePage({this.presetCustomerId, this.presetCustomerName, this.presetCustomerCode});
  @override
  ConsumerState<_OrderCreatePage> createState() => _OrderCreatePageState();
}

class _OrderCreatePageState extends ConsumerState<_OrderCreatePage> {
  Map<String, dynamic>? _customer; // {id, shop_name, code}
  final _notesCtrl = TextEditingController();
  final _qCtrl = TextEditingController();
  bool _submitting = false;

  // Phone's copy of the catalog and the extras.
  FieldOrderSettings _s = const FieldOrderSettings();
  bool _loading = true;
  List<CatalogProductRow> _products = [];
  Map<String, CatalogProductRow> _byId = {};
  Map<String, String> _hay = {};
  Map<String, String> _barcodes = {}; // lower-case code -> product id
  Map<String, String> _packCodes = {}; // master pack code -> product id
  Map<String, double> _stock = {};
  List<_Family> _families = [];
  Set<String> _inGrid = {};
  List<String> _brands = [];

  // This shop's last order (phone's copy).
  DateTime? _lastDate;
  List<(String, double)> _lastLines = [];

  // The order: product id -> pieces, in the order they were added.
  final LinkedHashMap<String, double> _cart = LinkedHashMap();

  int _tab = 0; // 0 This shop, 1 All products, 2 Offers
  bool _tabTouched = false; // the salesperson chose a tab: stop switching it for them
  bool _wasOnline = true;
  String? _brand;
  String? _openFam;
  final Set<String> _searchOpened = {}; // families already auto-opened by a search
  String _q = '';
  bool _review = false;

  // Offers.
  List<Map<String, dynamic>>? _allOffers; // org_active_offers, for the Offers tab
  bool _allOffersLoading = false;
  List<Map<String, dynamic>> _cartOffers = []; // scheme_suggest for this cart
  String _cartSig = '';
  String _offersSig = '';
  bool _allOffersTried = false;
  Timer? _offersTimer;
  final Map<String, bool> _shopPicks = {}; // scheme id -> foc_shop_picks
  final Map<String, Map<String, int>> _freePicks = {}; // scheme id -> product id -> pieces

  // New Product Launch: launches aimed at this customer + org offers (for the "add N more" nudge).
  List<Map<String, dynamic>> _launches = [];
  List<Map<String, dynamic>> _launchOffers = [];
  String? _launchesFor;

  @override
  void initState() {
    super.initState();
    if (widget.presetCustomerId != null) {
      _customer = {
        'id': widget.presetCustomerId,
        'shop_name': widget.presetCustomerName ?? '—',
        'code': widget.presetCustomerCode,
      };
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadLaunches());
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  @override
  void dispose() {
    _offersTimer?.cancel();
    _notesCtrl.dispose();
    _qCtrl.dispose();
    super.dispose();
  }

  bool get _preset => widget.presetCustomerId != null;
  String? get _orgId => ref.read(authControllerProvider).valueOrNull?.organizationId;
  bool get _online => ref.read(isOnlineStreamProvider).valueOrNull ?? true;
  AppDatabase get _db => ref.read(appDatabaseProvider);

  double get _total => _cart.entries.fold(0.0, (s, e) => s + e.value * (_byId[e.key]?.sellingPrice ?? 0));
  double get _pieces => _cart.values.fold(0.0, (s, v) => s + v);

  // ---- Loading ---------------------------------------------------------------

  Future<void> _start() async {
    await _loadCatalog();
    if (!mounted) return;
    setState(() {
      _loading = false;
      // Nothing to show on This shop yet: start on All products.
      if (!_tabTouched && _lastLines.isEmpty && _launches.isEmpty && _cart.isEmpty) _tab = 1;
    });
    await _loadLast();
    final org = _orgId;
    if (org != null && _online) {
      final ran = await FieldOrderingCache.refreshCatalogExtrasIfStale(_db, org);
      if (ran && mounted) await _loadCatalog();
    }
  }

  Future<void> _loadCatalog() async {
    final repo = ref.read(fieldOrderRepositoryProvider);
    FieldOrderSettings s = const FieldOrderSettings();
    try {
      s = await FieldOrderSettings.load(_db);
    } catch (_) {}
    List<CatalogProductRow> prods = [];
    try {
      prods = await repo.allActiveProducts();
    } catch (_) {}
    List<SpecFamilyRow> fams = [];
    if (s.specGrids) {
      try {
        fams = await repo.specFamilies();
      } catch (_) {}
    }
    Map<String, double> stock = {};
    if (s.showStock || s.blockOutOfStock) {
      try {
        stock = await repo.stock();
      } catch (_) {}
    }
    Map<String, String> packCodes = {};
    try {
      packCodes = await repo.packBarcodes();
    } catch (_) {}

    final byId = {for (final p in prods) p.id: p};
    final barcodes = <String, String>{};
    final hay = <String, String>{};
    final brands = <String>{};
    for (final p in prods) {
      final bc = p.barcode?.trim().toLowerCase() ?? '';
      if (bc.isNotEmpty) barcodes.putIfAbsent(bc, () => p.id);
      final b = p.productSubGroup?.trim() ?? '';
      if (b.isNotEmpty) brands.add(b);
      hay[p.id] = [p.name, p.sku ?? '', b, p.barcode ?? '', p.specRow ?? '', p.specCol ?? '']
          .join(' ')
          .toLowerCase();
    }

    // Spec grids: one card per family; each cell is a real product.
    final families = <_Family>[];
    final inGrid = <String>{};
    if (s.specGrids && fams.isNotEmpty) {
      final byFam = <String, List<CatalogProductRow>>{};
      for (final p in prods) {
        final f = p.specFamilyId, r = p.specRow, c = p.specCol;
        if (f == null || r == null || c == null) continue;
        (byFam[f] ??= []).add(p);
      }
      List<String> order(String json, Iterable<String> present) {
        List<String> given = const [];
        try {
          given = [for (final x in (jsonDecode(json) as List)) '$x'];
        } catch (_) {}
        final set = present.toSet();
        final out = [for (final x in given) if (set.contains(x)) x];
        for (final x in present) {
          if (!out.contains(x)) out.add(x);
        }
        return out;
      }

      for (final f in fams) {
        final list = byFam[f.id];
        if (list == null || list.isEmpty) continue;
        final cells = <String, CatalogProductRow>{};
        for (final p in list) {
          cells.putIfAbsent('${p.specRow}|${p.specCol}', () => p);
        }
        final rows = order(f.rowOrderJson, list.map((p) => p.specRow!));
        final cols = order(f.colOrderJson, list.map((p) => p.specCol!));
        final count = <String, int>{};
        for (final p in list) {
          final b = p.productSubGroup?.trim() ?? '';
          if (b.isNotEmpty) count[b] = (count[b] ?? 0) + 1;
        }
        final brand = count.isEmpty ? '' : (count.entries.toList()..sort((a, b) => b.value - a.value)).first.key;
        families.add(_Family(f, rows, cols, cells, brand));
        inGrid.addAll(cells.values.map((p) => p.id));
      }
      families.sort((a, b) => a.row.name.toLowerCase().compareTo(b.row.name.toLowerCase()));
    }

    if (!mounted) return;
    setState(() {
      _s = s;
      _products = prods;
      _byId = byId;
      _hay = hay;
      _barcodes = barcodes;
      _packCodes = packCodes;
      _stock = stock;
      _families = families;
      _inGrid = inGrid;
      _brands = brands.toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      if (_brand != null && !_brands.contains(_brand)) _brand = null;
      if (_openFam == null && families.length == 1) _openFam = families.first.row.id;
    });
  }

  /// This shop's last order from the phone; with signal, refreshed for this shop.
  Future<void> _loadLast({bool fetch = true}) async {
    final cid = _customer?['id'] as String?;
    if (cid == null || !_s.repeatLast) {
      if (_lastLines.isNotEmpty && mounted) setState(() { _lastLines = []; _lastDate = null; });
      return;
    }
    try {
      final r = await ref.read(fieldOrderRepositoryProvider).lastOrder(cid);
      final lines = <(String, double)>[];
      if (r != null) {
        for (final l in (jsonDecode(r.linesJson) as List? ?? const [])) {
          if (l is! Map) continue;
          final pid = '${l['product_id'] ?? ''}';
          final q = (l['qty'] as num?)?.toDouble() ?? 0;
          if (pid.isNotEmpty && q > 0) lines.add((pid, q));
        }
      }
      if (!mounted || _customer?['id'] != cid) return;
      setState(() {
        _lastLines = lines;
        _lastDate = r?.invoiceDate;
        if (!_tabTouched && lines.isNotEmpty && _cart.isEmpty && !_loading) _tab = 0;
      });
    } catch (_) {}
    final org = _orgId;
    if (fetch && org != null && _online) {
      await FieldOrderingCache.refreshLastOrders(_db, org, [cid], force: true);
      if (mounted && _customer?['id'] == cid) await _loadLast(fetch: false);
    }
  }

  /// Active launches aimed at the chosen customer. Silent on any failure (offline,
  /// NPL off, SQL not run): the order screen then looks exactly as before.
  Future<void> _loadLaunches() async {
    final cid = _customer?['id'] as String?;
    if (cid == null || _launchesFor == cid) return;
    _launchesFor = cid;
    try {
      final r = await Supabase.instance.client.rpc('npl_customer_launches', params: {'p_customer': cid});
      final list = [for (final e in (r as List? ?? const [])) Map<String, dynamic>.from(e as Map)];
      var offers = <Map<String, dynamic>>[];
      final orgId = _orgId;
      if (list.isNotEmpty && orgId != null) {
        try {
          final o = await Supabase.instance.client.rpc('org_active_offers', params: {'p_org': orgId});
          if (o is List) offers = [for (final s in o) Map<String, dynamic>.from(s as Map)];
        } catch (_) {}
      }
      if (!mounted || _launchesFor != cid) return;
      setState(() {
        _launches = list;
        _launchOffers = offers;
        if (!_tabTouched && list.isNotEmpty && _cart.isEmpty) _tab = 0;
      });
    } catch (_) {
      if (mounted && _launchesFor == cid) setState(() => _launches = []);
    }
  }

  bool _isLaunchProduct(String? pid) => pid != null && _launches.any((l) => l['product_id'] == pid);

  Future<void> _addLaunchProduct(Map<String, dynamic> l) async {
    final pid = l['product_id'] as String?;
    if (pid == null) return;
    var p = _byId[pid];
    p ??= await ref.read(fieldOrderRepositoryProvider).productById(pid);
    if (p == null) { _snack('Launch product is not on your phone yet. Sync and try again.'); return; }
    if (!mounted) return;
    _byId.putIfAbsent(p.id, () => p!);
    await _openKeypad(p);
  }

  // ---- Stock and quantities --------------------------------------------------

  StockInfo _stockOf(CatalogProductRow p) => stockOf(p, _stock);
  bool _blocked(CatalogProductRow p) => _s.blockOutOfStock && _stockOf(p).tone == StockTone.out;

  String _stockText(CatalogProductRow p) {
    if (!_s.showStock && !_blocked(p)) return '';
    return stockLabel(_stockOf(p), style: _s.stockStyle, canOrderOut: !_s.blockOutOfStock);
  }

  String _qty(CatalogProductRow p, double pcs) => qtyText(pcs, p, packs: _s.orderInPacks);

  double? _lastQtyOf(String pid) {
    for (final l in _lastLines) {
      if (l.$1 == pid) return l.$2;
    }
    return null;
  }

  void _setQty(String pid, double pcs) {
    setState(() {
      if (pcs <= 0) {
        _cart.remove(pid);
      } else {
        _cart[pid] = pcs;
      }
    });
  }

  Future<void> _openKeypad(CatalogProductRow p) async {
    FocusScope.of(context).unfocus();
    if (_blocked(p)) { _snack('${p.name} is out of stock. Orders for it are off.'); return; }
    final v = await showQtyKeypad(
      context,
      product: p,
      current: _cart[p.id] ?? 0,
      packs: _s.orderInPacks,
      lastQty: _lastQtyOf(p.id),
      stockText: _stockText(p),
      stockFg: stockColor(_stockOf(p).tone),
    );
    if (v == null || !mounted) return;
    _setQty(p.id, v);
  }

  void _repeatAll() {
    var n = 0, skipped = 0;
    setState(() {
      for (final l in _lastLines) {
        final p = _byId[l.$1];
        if (p == null || _blocked(p)) { skipped++; continue; }
        _cart[l.$1] = l.$2;
        n++;
      }
    });
    _snack(skipped == 0
        ? 'Filled $n item${n == 1 ? '' : 's'} from the last order'
        : 'Filled $n item${n == 1 ? '' : 's'}. $skipped could not be added (out of stock or not on your phone).');
  }

  // ---- Scan --------------------------------------------------------------------

  FieldScanResult _onScan(String code) {
    final k = code.trim().toLowerCase();
    CatalogProductRow? p;
    double add = 1;
    String how = '1 pc';
    final packPid = _packCodes[k];
    if (packPid != null && _byId[packPid] != null) {
      p = _byId[packPid]!;
      final pk = packOf(p);
      if (pk > 0) { add = pk.toDouble(); how = '1 ${packNameOf(p)} ($pk pcs)'; }
    } else {
      final pid = _barcodes[k];
      if (pid != null) p = _byId[pid];
      if (p != null) {
        final pk = _s.orderInPacks ? packOf(p) : 0;
        if (pk > 0) { add = pk.toDouble(); how = '1 ${packNameOf(p)} ($pk pcs)'; }
      }
    }
    if (p == null) {
      return FieldScanResult(ok: false, title: 'This code is not in your product list', detail: code.trim());
    }
    if (_blocked(p)) {
      return FieldScanResult(ok: false, title: '${p.name} is out of stock', detail: 'Orders for it are off.');
    }
    final prod = p;
    _setQty(prod.id, (_cart[prod.id] ?? 0) + add);
    return FieldScanResult(
      ok: true,
      title: prod.name,
      detail: '+ $how · now ${_qty(prod, _cart[prod.id] ?? 0)} in order',
      undo: () {
        if (!mounted) return;
        final now = _cart[prod.id] ?? 0;
        _setQty(prod.id, now - add < 0 ? 0 : now - add);
      },
    );
  }

  Future<void> _openScan() async {
    FocusScope.of(context).unfocus();
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => FieldScanPage(
        onCode: _onScan,
        summary: () => '${_cart.length} items · Rs ${fmtRs(_total)}',
      ),
    ));
    if (mounted) setState(() {});
  }

  // ---- Customer ------------------------------------------------------------------

  Future<void> _pickCustomer() async {
    final orgId = _orgId; if (orgId == null) return;
    final chosen = await showModalBottomSheet<Map<String, dynamic>>(
      context: context, isScrollControlled: true, backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (ctx) => _SearchSheet(
        title: 'Select customer', hint: 'Search shop name…',
        onSearch: (q) async {
          final rows =
              await ref.read(fieldOrderRepositoryProvider).searchCustomers(q);
          return rows
              .map((c) => {
                    'id': c.id,
                    'shop_name': c.shopName,
                    'code': c.code,
                  })
              .toList();
        },
        titleOf: (r) => r['shop_name'] as String? ?? '—',
        subtitleOf: (r) => (r['code'] as String?) ?? '',
      ),
    );
    if (chosen != null) {
      setState(() {
        _customer = chosen; _launches = []; _launchOffers = []; _launchesFor = null;
        _lastLines = []; _lastDate = null; _cartSig = '';
      });
      _loadLaunches();
      _loadLast();
    }
  }

  // ---- Offers ----------------------------------------------------------------------

  String _sigNow() => '${_cart.entries.map((e) => '${e.key}:${e.value}').join(',')}@${_customer?['id'] ?? ''}';

  void _scheduleCartOffers() {
    final sig = _sigNow();
    if (sig == _cartSig) return;
    _cartSig = sig;
    _offersTimer?.cancel();
    _offersTimer = Timer(const Duration(milliseconds: 700), _refreshCartOffers);
  }

  /// The offers the current cart already qualifies for (scheme_suggest), as
  /// today. With signal the server answers; without it the saved copy does.
  Future<void> _refreshCartOffers() async {
    final orgId = _orgId;
    final cust = _customer;
    final sig = _sigNow();
    if (orgId == null || cust == null || _cart.isEmpty) {
      if (mounted) setState(() { _cartOffers = []; _offersSig = sig; _freePicks.clear(); });
      return;
    }
    final items = [
      for (final e in _cart.entries)
        {
          'product_id': e.key,
          'qty': e.value,
          'unit_price': _byId[e.key]?.sellingPrice ?? 0,
        },
    ];
    // No signal (or the server did not answer): work the offers out from the
    // schemes saved on this phone.
    Future<bool> fromPhone() async {
      List<Map<String, dynamic>>? local;
      try {
        local = await OfflineSchemes.suggest(
          _db,
          orgId: orgId,
          branchId: null,
          customerId: cust['id'] as String?,
          lines: items,
          familyOf: (pid) => _byId[pid]?.specFamilyId,
        );
      } catch (_) {
        local = null;
      }
      if (local == null) return false;
      if (_s.freePick) await _loadShopPicks(local);
      if (!mounted || sig != _sigNow()) return true;
      setState(() {
        _cartOffers = local!;
        _offersSig = sig;
        _prunePicks();
      });
      return true;
    }

    if (!_online) {
      if (await fromPhone()) return;
      // Nothing saved yet: checked again when signal comes back.
      if (mounted) setState(() { _cartOffers = []; _offersSig = ''; });
      return;
    }
    try {
      final res = await Supabase.instance.client.rpc('scheme_suggest', params: {
        'p_org': orgId,
        'p_branch': null,
        'p_customer': cust['id'],
        'p_lines': items,
      });
      if (res is! List) return;
      final list = [for (final s in res) Map<String, dynamic>.from(s as Map)];
      if (_s.freePick) await _loadShopPicks(list);
      if (!mounted || sig != _sigNow()) return;
      setState(() {
        _cartOffers = list;
        _offersSig = sig;
        _prunePicks();
      });
    } catch (_) {
      if (await fromPhone()) return;
      if (mounted && sig == _sigNow()) setState(() { _cartOffers = []; _offersSig = ''; });
    }
  }

  /// Which free-goods offers let the shop pick the free pieces. Read from the
  /// offer result when it carries foc_shop_picks, else from the schemes table.
  Future<void> _loadShopPicks(List<Map<String, dynamic>> list) async {
    final missing = <String>[];
    for (final s in list) {
      if (s['type'] != 'foc') continue;
      final id = '${s['scheme_id'] ?? s['id'] ?? ''}';
      if (id.isEmpty) continue;
      if (s.containsKey('foc_shop_picks')) {
        _shopPicks[id] = s['foc_shop_picks'] == true;
      } else if (!_shopPicks.containsKey(id)) {
        missing.add(id);
      }
    }
    if (missing.isEmpty) return;
    try {
      final rows = await Supabase.instance.client
          .from('schemes')
          .select('id, foc_shop_picks')
          .inFilter('id', missing);
      for (final r in rows as List) {
        _shopPicks['${r['id']}'] = r['foc_shop_picks'] == true;
      }
    } catch (_) {}
    for (final id in missing) {
      _shopPicks.putIfAbsent(id, () => false);
    }
  }

  bool get _offersCurrent => _offersSig.isNotEmpty && _offersSig == _sigNow();

  List<_FreeOffer> get _freeOffers {
    if (!_offersCurrent) return const [];
    final out = <_FreeOffer>[];
    for (final s in _cartOffers) {
      final type = s['type'] as String?;
      if (type != 'foc' && type != 'combo') continue;
      final id = '${s['scheme_id'] ?? s['id'] ?? ''}';
      final items = <(String, double)>[];
      for (final fi in (s['free_items'] as List? ?? const [])) {
        if (fi is! Map) continue;
        final pid = '${fi['free_product_id'] ?? ''}';
        final q = (fi['free_qty'] as num?)?.toDouble() ?? 0;
        if (pid.isNotEmpty && q > 0) items.add((pid, q));
      }
      if (items.isEmpty) continue;
      final count = items.fold<double>(0, (a, b) => a + b.$2).round();
      var pickFrom = <CatalogProductRow>[];
      if (_s.freePick && type == 'foc' && _shopPicks[id] == true) {
        final fp = _byId[items.first.$1];
        if (fp != null && fp.specFamilyId != null && fp.specRow != null) {
          final fam = _families.where((f) => f.row.id == fp.specFamilyId).toList();
          if (fam.isNotEmpty) {
            // Every product of the family (all rows and columns), row by row.
            pickFrom = [
              for (final r in fam.first.rows)
                for (final c in fam.first.cols)
                  if (fam.first.cells['$r|$c'] != null) fam.first.cells['$r|$c']!,
            ];
          } else {
            pickFrom = _products
                .where((p) => p.specFamilyId == fp.specFamilyId)
                .toList();
          }
        }
      }
      out.add(_FreeOffer(id, '${s['name'] ?? 'Offer'}', count, items, pickFrom));
    }
    return out;
  }

  /// Picks stay only while the offer still gives the same number of pieces.
  void _prunePicks() {
    final offers = {for (final o in _freeOffers) o.schemeId: o};
    _freePicks.removeWhere((id, m) {
      final o = offers[id];
      if (o == null || !o.canPick) return true;
      return m.values.fold<int>(0, (a, b) => a + b) != o.count;
    });
  }

  Future<void> _chooseFree(_FreeOffer o) async {
    final picked = _freePicks[o.schemeId];
    final initial = <String, int>{};
    if (picked != null) {
      initial.addAll(picked);
    } else {
      for (final it in o.items) {
        if (o.pickFrom.any((p) => p.id == it.$1)) initial[it.$1] = (initial[it.$1] ?? 0) + it.$2.round();
      }
      if (initial.values.fold<int>(0, (a, b) => a + b) != o.count) initial.clear();
    }
    final famName = _families.where((f) => f.row.id == o.pickFrom.first.specFamilyId).map((f) => f.row.name).firstOrNull;
    final r = await showFreePicker(
      context,
      offerText: '${o.name}: ${o.count} free. The shop picks which ${famName ?? 'items'} they get.',
      freeCount: o.count,
      rows: [
        for (final p in o.pickFrom)
          FreePickRow(
              p,
              (p.specRow?.isNotEmpty == true && p.specCol?.isNotEmpty == true)
                  ? '${p.specRow} ${p.specCol}'
                  : p.name,
              _cart[p.id] ?? 0),
      ],
      initial: initial,
    );
    if (r == null || !mounted) return;
    setState(() => _freePicks[o.schemeId] = r);
  }

  /// Free pieces saved on the order: only the ones the salesperson picked.
  List<Map<String, dynamic>> _freeItemsForSave() {
    if (!_s.freePick) return const [];
    final offers = {for (final o in _freeOffers) o.schemeId: o};
    final out = <Map<String, dynamic>>[];
    _freePicks.forEach((id, m) {
      final o = offers[id];
      if (o == null || m.values.fold<int>(0, (a, b) => a + b) != o.count) return;
      m.forEach((pid, q) {
        if (q <= 0) return;
        out.add({'product_id': pid, 'uom_id': _byId[pid]?.baseUomId, 'qty': q, 'scheme_id': id});
      });
    });
    return out;
  }

  Future<void> _loadAllOffers() async {
    final orgId = _orgId;
    if (orgId == null || _allOffersLoading) return;
    _allOffersTried = true;
    if (!_online) {
      // No signal: the list saved on this phone, if there is one.
      final saved = await OfflineSchemes.savedOffers(_db, orgId);
      if (!mounted) return;
      setState(() { if (saved != null) _allOffers = saved; });
      return;
    }
    setState(() => _allOffersLoading = true);
    List<Map<String, dynamic>> offers;
    try {
      final res = await Supabase.instance.client.rpc('org_active_offers', params: {'p_org': orgId});
      offers = res is List ? [for (final s in res) Map<String, dynamic>.from(s as Map)] : [];
      if (res is List) {
        try { await _db.setConfig(OfflineSchemes.offersKey(orgId), jsonEncode(offers)); } catch (_) {}
      }
    } catch (_) {
      // No answer: the saved list if there is one, else no offers.
      offers = await OfflineSchemes.savedOffers(_db, orgId) ?? [];
    }
    if (!mounted) return;
    setState(() { _allOffers = offers; _allOffersLoading = false; });
  }

  // ---- Submit ------------------------------------------------------------------------

  Future<void> _submit() async {
    final user = ref.read(authControllerProvider).valueOrNull;
    final orgId = user?.organizationId;
    if (_customer == null) { _snack('Select a customer first'); return; }
    if (_cart.isEmpty) { _snack('Add at least one product'); return; }
    if (orgId == null || user == null) { _snack('Session error — please sign in again'); return; }
    setState(() => _submitting = true);
    try {
      final free = _freeItemsForSave();
      await ref.read(fieldOrderRepositoryProvider).createLocal(
            customerId: _customer!['id'] as String,
            salespersonId: user.id,
            notes: _notesCtrl.text.trim().isEmpty
                ? null
                : _notesCtrl.text.trim(),
            lines: [
              for (final e in _cart.entries)
                OrderLineInput(
                  productId: e.key,
                  name: _byId[e.key]?.name ?? '',
                  uomId: _byId[e.key]?.baseUomId,
                  qty: e.value,
                  price: _byId[e.key]?.sellingPrice ?? 0,
                ),
            ],
            freeItems: free.isEmpty ? null : free,
          );
      // Kick the sync: online it pushes within milliseconds; offline it stays
      // pending and drains on reconnect. The order is saved locally either way.
      ref.read(syncControllerProvider.notifier).flushPending();
      ref.read(soundControllerProvider.notifier).play(AppSound.orderSent);
      if (!mounted) return;
      _snack('Order submitted for review');
      Navigator.of(context).pop();
    } catch (e) {
      _snack('Could not save order: $e');
      setState(() => _submitting = false);
    }
  }

  void _snack(String m) { if (!mounted) return; ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating)); }

  // ---- Build -------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final online = ref.watch(isOnlineStreamProvider).valueOrNull ?? true;
    if (online && !_wasOnline) _cartSig = ''; // signal is back: check offers again
    _wasOnline = online;
    // Recompute the qualifying offers whenever the cart changes.
    WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _scheduleCartOffers(); });
    return PopScope(
      canPop: !_review,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _review) setState(() => _review = false);
      },
      child: Scaffold(
        backgroundColor: AppColors.scaffoldLight,
        body: SafeArea(
          bottom: false,
          child: _review ? _reviewView(online) : _orderView(online),
        ),
      ),
    );
  }

  Widget _netPill(bool online) {
    final bg = online ? const Color(0xFFECFDF5) : const Color(0xFFFFFBEB);
    final fg = online ? const Color(0xFF047857) : const Color(0xFF92400E);
    final bd = online ? const Color(0xFFA7F3D0) : const Color(0xFFFDE68A);
    return Container(
      height: 30,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(999), border: Border.all(color: bd)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Container(width: 8, height: 8, decoration: BoxDecoration(color: online ? AppColors.success : AppColors.warning, shape: BoxShape.circle)),
        const SizedBox(width: 6),
        Text(online ? 'Online' : 'No signal', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: fg)),
      ]),
    );
  }

  Widget _header({required String title, required String sub, required VoidCallback onBack, Widget? trailing}) {
    return Container(
      color: Colors.white,
      padding: const EdgeInsets.fromLTRB(4, 6, 12, 8),
      child: Row(children: [
        IconButton(
          icon: const Icon(Icons.chevron_left, size: 28),
          tooltip: 'Back',
          onPressed: onBack,
        ),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
            if (sub.isNotEmpty)
              Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12, color: AppColors.textSecondaryLight)),
          ]),
        ),
        if (trailing != null) trailing,
      ]),
    );
  }

  Widget _orderView(bool online) {
    final cust = _customer;
    final code = (cust?['code'] as String?)?.trim() ?? '';
    final hasQ = _q.trim().isNotEmpty;
    return Column(children: [
      _header(
        title: cust == null ? 'New order' : (cust['shop_name'] as String? ?? '—'),
        sub: cust == null ? 'Choose the shop first' : (code.isEmpty ? 'New order' : '#$code · New order'),
        onBack: () => Navigator.of(context).maybePop(),
        trailing: cust == null || !_preset
            ? Row(mainAxisSize: MainAxisSize.min, children: [
                TextButton(onPressed: _pickCustomer, child: Text(cust == null ? 'Select customer' : 'Change')),
                _netPill(online),
              ])
            : _netPill(online),
      ),
      Container(
        color: Colors.white,
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
        child: Row(children: [
          Expanded(
            child: SizedBox(
              height: 48,
              child: TextField(
                controller: _qCtrl,
                onChanged: (v) => setState(() => _q = v),
                textInputAction: TextInputAction.search,
                style: const TextStyle(fontSize: 16),
                decoration: InputDecoration(
                  hintText: 'Type any part: name, size, code',
                  prefixIcon: const Icon(Icons.search, size: 20),
                  suffixIcon: hasQ
                      ? IconButton(
                          icon: const Icon(Icons.close, size: 18),
                          tooltip: 'Clear search',
                          onPressed: () => setState(() { _qCtrl.clear(); _q = ''; }),
                        )
                      : null,
                  filled: true,
                  fillColor: const Color(0xFFF1F5F9),
                  contentPadding: EdgeInsets.zero,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: Color(0xFFE2E8F0))),
                  enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: Color(0xFFE2E8F0))),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Material(
            color: AppColors.textPrimaryLight,
            borderRadius: BorderRadius.circular(12),
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: _openScan,
              child: const SizedBox(
                width: 48,
                height: 48,
                child: Icon(Icons.qr_code_scanner, color: Colors.white, semanticLabel: 'Scan barcode'),
              ),
            ),
          ),
        ]),
      ),
      if (!hasQ)
        Container(
          decoration: const BoxDecoration(color: Colors.white, border: Border(bottom: BorderSide(color: AppColors.borderLight))),
          child: Row(children: [
            for (final t in const [(0, 'This shop'), (1, 'All products'), (2, 'Offers')])
              Expanded(
                child: InkWell(
                  onTap: () {
                    setState(() { _tab = t.$1; _tabTouched = true; });
                    if (t.$1 == 2 && _allOffers == null) _loadAllOffers();
                  },
                  child: Container(
                    height: 46,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      border: Border(bottom: BorderSide(color: _tab == t.$1 ? AppColors.primary : Colors.transparent, width: 3)),
                    ),
                    child: Text(t.$2,
                        style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: _tab == t.$1 ? AppColors.primaryDark : AppColors.textSecondaryLight)),
                  ),
                ),
              ),
          ]),
        ),
      Expanded(
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : hasQ
                ? _searchList()
                : _tab == 0
                    ? _shopTab()
                    : _tab == 1
                        ? _browseTab()
                        : _offersTab(online),
      ),
      _bottomBar(
        label: 'Check order',
        onPressed: _cart.isEmpty ? null : () { FocusScope.of(context).unfocus(); setState(() => _review = true); },
      ),
    ]);
  }

  String get _countText {
    final free = _freeOffers.fold<int>(0, (a, o) => a + o.count);
    return '${_cart.length} item${_cart.length == 1 ? '' : 's'} · ${fmtQty(_pieces)} pcs${free > 0 ? ' + $free free' : ''}';
  }

  Widget _bottomBar({required String label, required VoidCallback? onPressed, bool busy = false}) {
    return Container(
      decoration: const BoxDecoration(color: Colors.white, border: Border(top: BorderSide(color: AppColors.borderLight))),
      padding: EdgeInsets.fromLTRB(16, 10, 16, 12 + MediaQuery.of(context).padding.bottom),
      child: Row(children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Text(_countText, style: const TextStyle(fontSize: 12, color: AppColors.textSecondaryLight)),
            Text('Rs ${fmtRs(_total)}', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
          ]),
        ),
        SizedBox(
          height: 52,
          child: FilledButton(
            onPressed: busy ? null : onPressed,
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.primary,
              disabledBackgroundColor: const Color(0xFF94A3B8),
              padding: const EdgeInsets.symmetric(horizontal: 22),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
            ),
            child: busy
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                : Text(label, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: Colors.white)),
          ),
        ),
      ]),
    );
  }

  // ---- Lists -------------------------------------------------------------------------

  Widget _lazyList(List<Widget Function()> items) {
    return ListView.builder(
      padding: const EdgeInsets.all(12),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      itemCount: items.length,
      itemBuilder: (_, i) => Padding(padding: const EdgeInsets.only(bottom: 8), child: items[i]()),
    );
  }

  Widget _hint(String text) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Text(text, style: const TextStyle(fontSize: 12, color: AppColors.textSecondaryLight)),
      );

  Widget _searchList() {
    final toks = _q.trim().toLowerCase().split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList();
    final hits = _products.where((p) {
      final h = _hay[p.id] ?? '';
      return toks.every(h.contains);
    }).toList();
    // Same as the Browse tab: products that belong to a spec grid show as ONE grid card (the family),
    // not as separate rows. A family is shown when a product in it matches or its own name matches.
    final famOf = <String, _Family>{};
    for (final f in _families) {
      for (final p in f.products) {
        famOf[p.id] = f;
      }
    }
    final fams = <_Family>[];
    final singles = <CatalogProductRow>[];
    for (final p in hits) {
      final f = famOf[p.id];
      if (f == null) {
        singles.add(p);
      } else if (!fams.contains(f)) {
        fams.add(f);
      }
    }
    for (final f in _families) {
      final h = '${f.row.name} ${f.brand}'.toLowerCase();
      if (!fams.contains(f) && toks.every(h.contains)) fams.add(f);
    }
    // One family found: open its grid so the matching cells are in front of the salesperson.
    if (fams.length == 1 && _openFam != fams.first.row.id && !_searchOpened.contains(fams.first.row.id)) {
      _searchOpened.add(fams.first.row.id);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _openFam = fams.first.row.id);
      });
    }
    const max = 60;
    final total = fams.length + singles.length;
    return _lazyList([
      () => _hint(total == 0
          ? 'Nothing found. Try fewer letters.'
          : '$total found${singles.length > max ? ', showing $max' : ''}'),
      for (final f in fams) () => _familyCard(f),
      for (final p in singles.take(max)) () => _productRow(p),
    ]);
  }

  Widget _empty(IconData icon, String text) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 40, horizontal: 24),
        child: Column(children: [
          Icon(icon, size: 40, color: AppColors.textTertiaryLight),
          const SizedBox(height: 8),
          Text(text, textAlign: TextAlign.center, style: const TextStyle(color: AppColors.textSecondaryLight)),
        ]),
      );

  Widget _shopTab() {
    final lastIds = {for (final l in _lastLines) l.$1};
    final showLast = _s.repeatLast && _lastLines.isNotEmpty;
    final others = [for (final pid in _cart.keys) if (!showLast || !lastIds.contains(pid)) pid];
    final items = <Widget Function()>[
      for (final l in _launches) () => _launchCard(l),
    ];
    if (showLast) {
      final total = _lastLines.fold<double>(0, (s, l) => s + l.$2 * (_byId[l.$1]?.sellingPrice ?? 0));
      final when = _lastDate == null ? '' : 'Last order ${DateFormat('d MMM').format(_lastDate!)} · ';
      items.add(() => Container(
            padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
            decoration: BoxDecoration(
              color: AppColors.infoLight,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFFBFDBFE)),
            ),
            child: Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Text('Bought here before', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 2),
                  Text('$when${_lastLines.length} items · Rs ${fmtRs(total)}',
                      style: const TextStyle(fontSize: 12, color: Color(0xFF334155))),
                ]),
              ),
              SizedBox(
                height: 44,
                child: FilledButton(
                  onPressed: _repeatAll,
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  child: const Text('Repeat all', style: TextStyle(fontWeight: FontWeight.w700)),
                ),
              ),
            ]),
          ));
      for (final l in _lastLines) {
        final p = _byId[l.$1];
        if (p == null) continue;
        items.add(() => _productRow(p, last: l.$2));
      }
    }
    if (others.isNotEmpty) {
      if (showLast) items.add(() => _hint('Also in this order'));
      for (final pid in others) {
        final p = _byId[pid];
        if (p != null) items.add(() => _productRow(p));
      }
    }
    if (items.isEmpty) {
      return _lazyList([
        () => _empty(Icons.add_shopping_cart_outlined,
            'No products yet.\nSearch above, pick from All products or scan a barcode.'),
      ]);
    }
    return _lazyList(items);
  }

  Widget _browseTab() {
    final fams = _families.where((f) => _brand == null || f.brand == _brand).toList();
    final singles = _products
        .where((p) => !_inGrid.contains(p.id) && (_brand == null || (p.productSubGroup?.trim() ?? '') == _brand))
        .toList();
    return _lazyList([
      if (_brands.isNotEmpty) () => _brandChips(),
      for (final f in fams) () => _familyCard(f),
      if (fams.isNotEmpty && singles.isNotEmpty) () => _hint('Other products'),
      for (final p in singles) () => _productRow(p),
      if (fams.isEmpty && singles.isEmpty)
        () => _empty(Icons.inventory_2_outlined,
            _products.isEmpty ? 'No products on your phone yet. Sync with signal and try again.' : 'No products for this brand.'),
    ]);
  }

  Widget _brandChips() {
    Widget chip(String? id, String label) {
      final on = _brand == id;
      return Padding(
        padding: const EdgeInsets.only(right: 8),
        child: Material(
          color: on ? AppColors.textPrimaryLight : Colors.white,
          shape: StadiumBorder(side: BorderSide(color: on ? AppColors.textPrimaryLight : const Color(0xFFCBD5E1))),
          child: InkWell(
            customBorder: const StadiumBorder(),
            onTap: () => setState(() => _brand = id),
            child: Container(
              height: 38,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              alignment: Alignment.center,
              child: Text(label,
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: on ? Colors.white : AppColors.textPrimaryLight)),
            ),
          ),
        ),
      );
    }

    return SizedBox(
      height: 38,
      child: ListView(scrollDirection: Axis.horizontal, children: [
        chip(null, 'All brands'),
        for (final b in _brands) chip(b, b),
      ]),
    );
  }

  Widget _productRow(CatalogProductRow p, {double? last}) {
    final n = _cart[p.id] ?? 0;
    final blocked = _blocked(p);
    final st = _stockText(p);
    final pk = _s.orderInPacks ? packOf(p) : 0;
    final meta = 'Rs ${fmtRs(p.sellingPrice)}${pk > 0 ? ' · ${packNameOf(p)} $pk' : ''}'
        '${(p.sku ?? '').trim().isNotEmpty ? ' · ${p.sku}' : ''}';
    final isLaunch = _isLaunchProduct(p.id);
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: n > 0 ? AppColors.primary : AppColors.borderLight),
      ),
      child: Row(children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Flexible(child: Text(p.name, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, height: 1.35))),
              if (isLaunch) ...[const SizedBox(width: 6), _launchBadge()],
            ]),
            const SizedBox(height: 2),
            Text.rich(TextSpan(
              style: const TextStyle(fontSize: 12, color: AppColors.textSecondaryLight),
              children: [
                TextSpan(text: meta),
                if (st.isNotEmpty)
                  TextSpan(text: ' · $st', style: TextStyle(color: stockColor(_stockOf(p).tone), fontWeight: FontWeight.w600)),
              ],
            )),
            if (last != null && last > 0 && !blocked) ...[
              const SizedBox(height: 6),
              SizedBox(
                height: 40,
                child: OutlinedButton.icon(
                  onPressed: () => _setQty(p.id, last),
                  icon: const Icon(Icons.replay, size: 16),
                  label: Text('Same as last: ${_qty(p, last)}',
                      semanticsLabel: 'Same as last time, ${fmtQty(last)} pieces',
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFF334155),
                    side: const BorderSide(color: Color(0xFF94A3B8)),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                ),
              ),
            ],
          ]),
        ),
        const SizedBox(width: 6),
        _qtyButton(p, n, blocked),
      ]),
    );
  }

  Widget _qtyButton(CatalogProductRow p, double n, bool blocked) {
    final on = n > 0;
    return SizedBox(
      height: 44,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 76, maxWidth: 124),
        child: OutlinedButton(
          onPressed: blocked ? null : () => _openKeypad(p),
          style: OutlinedButton.styleFrom(
            backgroundColor: on ? AppColors.primary : Colors.white,
            foregroundColor: on ? Colors.white : AppColors.primaryDark,
            side: BorderSide(color: on ? AppColors.primary : const Color(0xFFBFDBFE)),
            padding: const EdgeInsets.symmetric(horizontal: 10),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(blocked ? 'Out' : (on ? _qty(p, n) : 'Add'),
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
          ),
        ),
      ),
    );
  }

  Widget _familyCard(_Family f) {
    final open = _openFam == f.row.id;
    final inOrder = f.products.where((p) => _cart.containsKey(p.id)).length;
    final prices = f.products.map((p) => p.sellingPrice).toList();
    final minPrice = prices.isEmpty ? 0.0 : prices.reduce((a, b) => a < b ? a : b);
    final sub = [
      if (f.brand.isNotEmpty) f.brand,
      '${f.cells.length} items',
      'from Rs ${fmtRs(minPrice)}',
    ].join(' · ');
    final manyCols = f.cols.length > 4;
    const labelW = 64.0;
    const cellW = 74.0;

    Widget box({required String text, required Color bg, required Color fg, required Color bd, VoidCallback? onTap, required String label}) {
      return Semantics(
        button: onTap != null,
        label: label,
        child: Material(
          color: bg,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10), side: BorderSide(color: bd)),
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: onTap,
            child: SizedBox(
              height: 44,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 3),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(text, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: fg)),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    Widget cell(String r, String c) {
      final p = f.cells['$r|$c'];
      if (p == null) {
        return box(text: '—', bg: const Color(0xFFF8FAFC), fg: AppColors.textTertiaryLight, bd: const Color(0xFFF1F5F9), label: 'Not made');
      }
      final n = _cart[p.id] ?? 0;
      if (_blocked(p)) {
        return box(text: 'Out', bg: const Color(0xFFFEF2F2), fg: AppColors.dangerDark, bd: const Color(0xFFFECACA), label: '${p.name} out of stock');
      }
      final tone = _s.showStock ? _stockOf(p).tone : StockTone.unknown;
      if (n > 0) {
        return box(
          text: _qty(p, n),
          bg: AppColors.primary,
          fg: Colors.white,
          bd: AppColors.primary,
          label: '${p.name}, ${fmtQty(n)} pieces',
          onTap: () => _openKeypad(p),
        );
      }
      return box(
        text: tone == StockTone.out ? 'Out +' : '+',
        bg: tone == StockTone.low ? const Color(0xFFFFFBEB) : (tone == StockTone.out ? const Color(0xFFFEF2F2) : Colors.white),
        fg: tone == StockTone.out ? AppColors.dangerDark : AppColors.primaryDark,
        bd: tone == StockTone.low ? const Color(0xFFFDE68A) : (tone == StockTone.out ? const Color(0xFFFECACA) : const Color(0xFFBFDBFE)),
        label: '${p.name}, add',
        onTap: () => _openKeypad(p),
      );
    }

    Widget gridRow(Widget label, List<Widget> cells) {
      return Row(children: [
        SizedBox(width: labelW, child: label),
        for (final c in cells)
          manyCols
              ? Padding(padding: const EdgeInsets.only(left: 6), child: SizedBox(width: cellW, child: c))
              : Expanded(child: Padding(padding: const EdgeInsets.only(left: 6), child: c)),
      ]);
    }

    final grid = Column(mainAxisSize: MainAxisSize.min, children: [
      gridRow(
        Text(f.row.rowsLabel, style: const TextStyle(fontSize: 11, color: AppColors.textSecondaryLight)),
        [
          for (final c in f.cols)
            Text(c,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Color(0xFF334155))),
        ],
      ),
      for (final r in f.rows) ...[
        const SizedBox(height: 6),
        gridRow(
          Text(r, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
          [for (final c in f.cols) cell(r, c)],
        ),
      ],
    ]);

    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.borderLight),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        InkWell(
          onTap: () => setState(() => _openFam = open ? null : f.row.id),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 56),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 12, 10),
              child: Row(children: [
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(f.row.name, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 2),
                    Text(sub, style: const TextStyle(fontSize: 12, color: AppColors.textSecondaryLight)),
                  ]),
                ),
                if (inOrder > 0)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(color: AppColors.primaryLight, borderRadius: BorderRadius.circular(999)),
                    child: Text('$inOrder in order',
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.primaryDark)),
                  ),
                const SizedBox(width: 6),
                Icon(open ? Icons.expand_less : Icons.expand_more, color: AppColors.textSecondaryLight),
              ]),
            ),
          ),
        ),
        if (open)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              manyCols
                  ? SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: SizedBox(width: labelW + f.cols.length * (cellW + 6), child: grid),
                    )
                  : grid,
              const SizedBox(height: 8),
              Text(
                _s.showStock
                    ? 'Tap a cell to enter how many. Amber: few left. Red: out of stock.'
                    : 'Tap a cell to enter how many.',
                style: const TextStyle(fontSize: 12, color: AppColors.textSecondaryLight),
              ),
            ]),
          ),
      ]),
    );
  }

  // ---- Offers tab --------------------------------------------------------------------

  Widget _offersTab(bool online) {
    final offers = _allOffers;
    if (offers == null) {
      if (!online) {
        if (!_allOffersTried && !_allOffersLoading) {
          WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _loadAllOffers(); });
        }
        return _lazyList([
          () => _empty(Icons.signal_cellular_connected_no_internet_0_bar,
              'No offers saved on this phone yet.\nThey are saved the next time the phone has signal.'),
        ]);
      }
      if (!_allOffersLoading) WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _loadAllOffers(); });
      return const Center(child: CircularProgressIndicator());
    }
    if (offers.isEmpty) {
      return _lazyList([() => _empty(Icons.local_offer_outlined, 'No offers available right now.')]);
    }
    final cartQty = Map<String, double>.from(_cart);
    return _lazyList([
      if (!online) () => _hint('No signal. These offers were loaded earlier.'),
      for (final s in offers) () => _offerCard(s, cartQty),
      () => _hint('Offers are applied by our team when the order is processed.'),
    ]);
  }

  // (text, qualified) — mirrors the retailer app.
  (String, bool) _offerStatus(Map<String, dynamic> s, Map<String, double> cartQty) {
    final tqty = (s['trigger_qty'] as num?)?.toDouble();
    final tpid = s['trigger_product_id'] as String?;
    final pname = (s['trigger_product_name'] as String?)?.trim() ?? '';
    if (tqty == null || tqty <= 0) return ('', false);
    if (tpid != null) {
      final have = cartQty[tpid] ?? 0;
      if (have >= tqty) return ('In cart', true);
      return ('Add ${fmtQty(tqty - have)} more of $pname', false);
    }
    final any = cartQty.values.any((q) => q >= tqty);
    if (any) return ('In cart', true);
    return ('Add ${fmtQty(tqty)}+ of any item to unlock', false);
  }

  Widget _offerCard(Map<String, dynamic> s, Map<String, double> cartQty) {
    final type = s['type'] as String?;
    final isFree = type == 'foc' || type == 'combo';
    final st = _offerStatus(s, cartQty);
    final benefit = ((s['benefit'] as String?) ?? '').trim();
    final desc = ((s['description'] as String?) ?? '').trim();
    final tpid = s['trigger_product_id'] as String?;
    final tp = tpid == null ? null : _byId[tpid];
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.borderLight),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(child: Text((s['name'] as String?) ?? '', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700))),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: isFree ? AppColors.successLight : AppColors.primaryLight,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(isFree ? 'Free goods' : (type == 'promo_price' ? 'Special price' : 'Discount'),
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: isFree ? const Color(0xFF047857) : AppColors.primaryDark)),
          ),
        ]),
        if (benefit.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(benefit, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.primary)),
        ],
        if (desc.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(desc, style: const TextStyle(fontSize: 12.5, color: Color(0xFF334155), height: 1.35)),
        ],
        if (st.$1.isNotEmpty || tp != null) ...[
          const SizedBox(height: 8),
          Row(children: [
            Expanded(
              child: Text(st.$1,
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: st.$2 ? const Color(0xFF047857) : AppColors.warningDark)),
            ),
            if (tp != null)
              SizedBox(
                height: 40,
                child: OutlinedButton(
                  onPressed: () => _openKeypad(tp),
                  style: OutlinedButton.styleFrom(
                    backgroundColor: AppColors.infoLight,
                    foregroundColor: AppColors.primaryDark,
                    side: const BorderSide(color: Color(0xFFBFDBFE)),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                  child: const Text('Add item', style: TextStyle(fontWeight: FontWeight.w700)),
                ),
              ),
          ]),
        ],
      ]),
    );
  }

  // ---- Check order -------------------------------------------------------------------

  Widget _reviewView(bool online) {
    final cust = _customer;
    final groups = <String, List<String>>{};
    for (final pid in _cart.keys) {
      final b = _byId[pid]?.productSubGroup?.trim() ?? '';
      (groups[b.isEmpty ? 'Other' : b] ??= []).add(pid);
    }
    final keys = groups.keys.toList()..sort((a, b) => a == 'Other' ? 1 : (b == 'Other' ? -1 : a.compareTo(b)));
    final free = _freeOffers;
    final children = <Widget>[
      if (_cart.keys.any(_isLaunchProduct))
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(color: AppColors.primary.withValues(alpha: 0.08), borderRadius: BorderRadius.circular(10), border: Border.all(color: AppColors.primary.withValues(alpha: 0.35))),
          child: const Row(children: [
            Icon(Icons.rocket_launch, size: 16, color: AppColors.primary),
            SizedBox(width: 8),
            Expanded(child: Text('Launch product in this order. The outlet is ticked in Product launch once the order is invoiced.', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600))),
          ]),
        ),
      for (final k in keys) _reviewGroup(k, groups[k]!),
      if (_offersCurrent && _cartOffers.isNotEmpty) _cartOffersBanner(),
      if (!online && _cart.isNotEmpty)
        _hint(_offersCurrent
            ? 'No signal: offers are worked out from the copy saved on this phone. The office checks them when it processes the order.'
            : 'No signal: offers are not shown. The office applies them when it processes the order.'),
      if (free.isNotEmpty) _freeCard(free),
      Container(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16), border: Border.all(color: AppColors.borderLight)),
        child: Column(children: [
          _sumRow('Items', '${_cart.length}'),
          _sumRow('Pieces', fmtQty(_pieces)),
          if (free.isNotEmpty) _sumRow('Free pieces', '${free.fold<int>(0, (a, o) => a + o.count)}', green: true),
          const Divider(height: 14),
          Row(children: [
            const Expanded(child: Text('Order total', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800))),
            Text('Rs ${fmtRs(_total)}', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
          ]),
        ]),
      ),
      Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Note for the office (optional)', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Color(0xFF334155))),
        const SizedBox(height: 6),
        TextField(
          controller: _notesCtrl,
          minLines: 1,
          maxLines: 3,
          style: const TextStyle(fontSize: 16),
          decoration: InputDecoration(
            hintText: 'For example: deliver before 12',
            filled: true,
            fillColor: Colors.white,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: Color(0xFFE2E8F0))),
            enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: Color(0xFFE2E8F0))),
          ),
        ),
      ]),
      if (cust == null)
        OutlinedButton.icon(icon: const Icon(Icons.person_search, size: 18), label: const Text('Select customer'), onPressed: _pickCustomer),
    ];
    return Column(children: [
      _header(
        title: 'Check order',
        sub: cust == null ? 'No customer chosen yet' : (cust['shop_name'] as String? ?? '—'),
        onBack: () => setState(() => _review = false),
        trailing: SizedBox(
          height: 40,
          child: OutlinedButton(
            onPressed: () => setState(() => _review = false),
            style: OutlinedButton.styleFrom(
              backgroundColor: AppColors.infoLight,
              foregroundColor: AppColors.primaryDark,
              side: const BorderSide(color: Color(0xFFBFDBFE)),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            child: const Text('Add more', style: TextStyle(fontWeight: FontWeight.w700)),
          ),
        ),
      ),
      Expanded(
        child: ListView.separated(
          padding: const EdgeInsets.all(12),
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          itemCount: children.length,
          separatorBuilder: (_, __) => const SizedBox(height: 10),
          itemBuilder: (_, i) => children[i],
        ),
      ),
      _bottomBar(
        label: 'Submit order',
        busy: _submitting,
        onPressed: _cart.isEmpty ? null : _submit,
      ),
    ]);
  }

  Widget _sumRow(String a, String b, {bool green = false}) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(children: [
          Expanded(child: Text(a, style: const TextStyle(fontSize: 14, color: AppColors.textSecondaryLight))),
          Text(b, style: TextStyle(fontSize: 14, color: green ? const Color(0xFF047857) : AppColors.textPrimaryLight)),
        ]),
      );

  Widget _reviewGroup(String label, List<String> ids) {
    final sum = ids.fold<double>(0, (s, pid) => s + (_cart[pid] ?? 0) * (_byId[pid]?.sellingPrice ?? 0));
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16), border: Border.all(color: AppColors.borderLight)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Container(
          color: const Color(0xFFF8FAFC),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(children: [
            Expanded(child: Text(label, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700))),
            Text('${ids.length} item${ids.length == 1 ? '' : 's'} · Rs ${fmtRs(sum)}',
                style: const TextStyle(fontSize: 12, color: AppColors.textSecondaryLight)),
          ]),
        ),
        for (final pid in ids)
          if (_byId[pid] != null) _reviewLine(_byId[pid]!, _cart[pid] ?? 0),
      ]),
    );
  }

  Widget _reviewLine(CatalogProductRow p, double n) {
    final qt = _qty(p, n);
    final showPcs = qt != '${fmtQty(n)} pcs';
    return InkWell(
      onTap: () => _openKeypad(p),
      child: Container(
        constraints: const BoxConstraints(minHeight: 56),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: const BoxDecoration(border: Border(top: BorderSide(color: Color(0xFFF1F3F6)))),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Flexible(child: Text(p.name, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600))),
                if (_isLaunchProduct(p.id)) ...[const SizedBox(width: 6), _launchBadge()],
              ]),
              const SizedBox(height: 2),
              Text('$qt${showPcs ? ' (${fmtQty(n)} pcs)' : ''} × Rs ${fmtRs(p.sellingPrice)}',
                  style: const TextStyle(fontSize: 12, color: AppColors.textSecondaryLight)),
            ]),
          ),
          const SizedBox(width: 8),
          Text('Rs ${fmtRs(n * p.sellingPrice)}', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
        ]),
      ),
    );
  }

  Widget _freeCard(List<_FreeOffer> offers) {
    final anyPicked = offers.any((o) => _freePicks.containsKey(o.schemeId));
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: const Color(0xFFECFDF5),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFA7F3D0)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Free pieces on this order', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: Color(0xFF065F46))),
        for (final o in offers) ...[
          const SizedBox(height: 8),
          Row(children: [
            Expanded(child: Text('${o.name} · ${o.count} free', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Color(0xFF065F46)))),
            if (o.canPick)
              SizedBox(
                height: 40,
                child: OutlinedButton(
                  onPressed: () => _chooseFree(o),
                  style: OutlinedButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: const Color(0xFF047857),
                    side: const BorderSide(color: Color(0xFF6EE7B7)),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                  child: Text(_freePicks.containsKey(o.schemeId) ? 'Change' : 'Choose',
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                ),
              ),
          ]),
          const SizedBox(height: 4),
          for (final l in (_freePicks[o.schemeId]?.entries.map((e) => (e.key, e.value.toDouble())) ?? o.items))
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(children: [
                Expanded(child: Text(_byId[l.$1]?.name ?? 'Product', style: const TextStyle(fontSize: 13))),
                Text('${fmtQty(l.$2)} pcs', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
              ]),
            ),
        ],
        const SizedBox(height: 8),
        Text(
          anyPicked
              ? 'The pieces you chose go on the order as free lines. No need to write them in the note.'
              : 'The office adds these when it processes the order.',
          style: const TextStyle(fontSize: 12, color: Color(0xFF065F46)),
        ),
      ]),
    );
  }

  Widget _cartOffersBanner() {
    String benefit(Map<String, dynamic> s) {
      double d(dynamic v) => (v as num?)?.toDouble() ?? 0;
      switch (s['type'] as String?) {
        case 'foc':
          final ft = (s['free_text'] as String?)?.trim() ?? '';
          final fq = d(s['free_total']);
          return ft.isNotEmpty
              ? 'Get ${fq.toStringAsFixed(0)} free • $ft'
              : 'Get ${fq.toStringAsFixed(0)} free';
        case 'combo':
          final ft = (s['free_text'] as String?)?.trim() ?? '';
          return ft.isNotEmpty ? 'Combo: $ft' : 'Combo offer';
        case 'qty_slab':
          return 'Discount Rs. ${d(s['discount_total']).toStringAsFixed(2)}';
        case 'invoice_discount':
          final p = d(s['invoice_percent']);
          return '${p.toStringAsFixed(p % 1 == 0 ? 0 : 1)}% off invoice';
        case 'promo_price':
          return 'Special promo price';
        default:
          return '';
      }
    }

    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: const Color(0xFF10B981).withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFF10B981).withValues(alpha: 0.4)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Row(children: [
          Icon(Icons.card_giftcard, size: 15, color: Color(0xFF059669)),
          SizedBox(width: 6),
          Text('Offers on this order',
              style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  color: Color(0xFF059669))),
        ]),
        for (final s in _cartOffers)
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${s['name'] ?? ''}',
                  style: const TextStyle(
                      fontSize: 12.5, fontWeight: FontWeight.w700)),
              Text(benefit(s),
                  style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF059669))),
            ]),
          ),
      ]),
    );
  }

  // ---- New Product Launch card (kept as before) ---------------------------------------

  Widget _launchBadge() => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(color: AppColors.primary, borderRadius: BorderRadius.circular(5)),
        child: const Text('LAUNCH', style: TextStyle(color: Colors.white, fontSize: 9.5, fontWeight: FontWeight.w800, letterSpacing: 0.5)),
      );

  Widget _launchCard(Map<String, dynamic> l) {
    final pid = l['product_id'] as String?;
    final inCart = pid == null ? 0.0 : (_cart[pid] ?? 0);
    final orders = ((l['orders'] as num?) ?? 0).toInt();
    final outcome = l['outcome'] as String?;
    final reason = (l['reason'] as String?)?.trim() ?? '';
    final schemes = [for (final s in (l['schemes'] as List? ?? const [])) '$s'];
    // "Add N more" nudge from the org's own offers that trigger on this product.
    String? nudge; bool unlocked = false;
    for (final o in _launchOffers) {
      final tq = (o['trigger_qty'] as num?)?.toDouble() ?? 0;
      if (o['trigger_product_id'] != pid || tq <= 0) continue;
      final what = ((o['benefit'] as String?)?.trim().isNotEmpty == true ? o['benefit'] : o['name']) as String? ?? 'the offer';
      if (inCart >= tq) { nudge = 'Offer unlocked: $what'; unlocked = true; }
      else { nudge = 'Add ${fmtQty(tq - inCart)} more to get: $what'; }
      break;
    }
    final status = orders > 0
        ? 'Ordered $orders time${orders == 1 ? '' : 's'} before'
        : outcome == 'declined'
            ? (reason.isEmpty ? 'Declined earlier' : 'Declined earlier: $reason')
            : outcome == 'later'
                ? (reason.isEmpty ? 'Said they will order later' : 'Will order later: $reason')
                : 'Not ordered yet';
    final lp = pid == null ? null : _byId[pid];
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.primary.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.primary, width: 1.5),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Row(children: [
          Icon(Icons.rocket_launch, size: 14, color: AppColors.primary),
          SizedBox(width: 6),
          Text('LAUNCH PRODUCT', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, letterSpacing: 0.6, color: AppColors.primary)),
        ]),
        const SizedBox(height: 4),
        Text('${l['product_name'] ?? l['name']}', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
        Text(status, style: const TextStyle(fontSize: 12, color: AppColors.textSecondaryLight)),
        if (schemes.isNotEmpty) ...[
          const SizedBox(height: 6),
          Wrap(spacing: 6, runSpacing: 4, children: [
            for (final s in schemes)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(color: const Color(0xFFFFE08A), borderRadius: BorderRadius.circular(6)),
                child: Text(s, style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: Color(0xFF5A3E00))),
              ),
          ]),
        ],
        if (nudge != null) ...[
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: (unlocked ? const Color(0xFF10B981) : const Color(0xFFF59E0B)).withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(nudge, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: unlocked ? const Color(0xFF047857) : const Color(0xFF92400E))),
          ),
        ],
        const SizedBox(height: 8),
        inCart > 0
            ? Row(children: [
                const Icon(Icons.check_circle, size: 16, color: Color(0xFF059669)),
                const SizedBox(width: 6),
                Expanded(
                  child: Text('In this order: ${lp != null ? _qty(lp, inCart) : fmtQty(inCart)}',
                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: Color(0xFF047857))),
                ),
                TextButton(onPressed: () => _addLaunchProduct(l), child: const Text('Change')),
              ])
            : SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  icon: const Icon(Icons.add, size: 18),
                  label: const Text('Add to order'),
                  style: ElevatedButton.styleFrom(backgroundColor: AppColors.primary, foregroundColor: Colors.white),
                  onPressed: () => _addLaunchProduct(l),
                ),
              ),
      ]),
    );
  }
}

/// Reusable search bottom-sheet; taps return the chosen row.
class _SearchSheet extends StatefulWidget {
  final String title, hint;
  final Future<List<Map<String, dynamic>>> Function(String q) onSearch;
  final String Function(Map<String, dynamic>) titleOf;
  final String Function(Map<String, dynamic>) subtitleOf;
  const _SearchSheet({required this.title, required this.hint, required this.onSearch, required this.titleOf, required this.subtitleOf});
  @override
  State<_SearchSheet> createState() => _SearchSheetState();
}

class _SearchSheetState extends State<_SearchSheet> {
  final _ctrl = TextEditingController();
  List<Map<String, dynamic>> _results = [];
  bool _loading = true;
  String? _error;

  @override
  void initState() { super.initState(); _run(''); }
  @override
  void dispose() { _ctrl.dispose(); super.dispose(); }

  Future<void> _run(String q) async {
    setState(() { _loading = true; _error = null; });
    try {
      final r = await widget.onSearch(q);
      if (!mounted) return;
      setState(() { _results = r; _loading = false; });
    } catch (e) {
      if (!mounted) return;
      final s = e.toString().toLowerCase();
      setState(() { _loading = false; _error = (s.contains('connection') || s.contains('socket') || s.contains('network')) ? 'No connection' : 'Search failed'; });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SizedBox(height: MediaQuery.of(context).size.height * 0.75, child: Column(children: [
        const SizedBox(height: 10),
        Container(width: 40, height: 4, decoration: BoxDecoration(color: AppColors.borderLight, borderRadius: BorderRadius.circular(2))),
        Padding(padding: const EdgeInsets.all(16), child: Row(children: [
          Text(widget.title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          const Spacer(),
          IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(context)),
        ])),
        Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: TextField(
          controller: _ctrl, autofocus: true,
          decoration: InputDecoration(hintText: widget.hint, prefixIcon: const Icon(Icons.search), isDense: true, border: const OutlineInputBorder()),
          textInputAction: TextInputAction.search,
          onSubmitted: _run,
          onChanged: (v) { if (v.isEmpty || v.length >= 2) _run(v); },
        )),
        const SizedBox(height: 8),
        Expanded(child: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
            ? Center(child: Text(_error!, style: TextStyle(color: AppColors.textSecondaryLight)))
            : _results.isEmpty
              ? Center(child: Text('No results', style: TextStyle(color: AppColors.textSecondaryLight)))
              : ListView.builder(itemCount: _results.length, itemBuilder: (_, i) {
                  final r = _results[i];
                  return ListTile(
                    title: Text(widget.titleOf(r), style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                    subtitle: Text(widget.subtitleOf(r), style: const TextStyle(fontSize: 12)),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.pop(context, r),
                  );
                })),
      ])),
    );
  }
}

