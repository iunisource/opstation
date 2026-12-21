// ignore_for_file: avoid_web_libraries_in_flutter
import 'dart:html' as html;
import 'dart:typed_data';
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/format/money.dart';
import '../../../core/layout/main_layout.dart' show customerSupervisePendingProvider;
import '../../../core/pdf/price_list_pdf.dart';
import '../../../core/permissions/access_control.dart'; // accessSyncProvider (production module gate)
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/product_picker.dart';
import '../../auth/auth_controller.dart';
import 'customer_history_screen.dart';
import 'customer_edit_review.dart';
import 'customer_other_locations.dart';
import '../../intelligence/services/autopilot.dart';
import '../../product_lines/product_line_rules.dart';
import '../../product_lines/product_lines_repo.dart';
import 'customer_shop_notes.dart';
import '../../erp/widgets/customer_receipt_dialog.dart';
import '../../erp/widgets/record_collection_launcher.dart';
import '../../../core/format/time_format.dart';

/// Customer 360 — a unified view of a single shop:
///  • Overview     : profile, location, credit vs current outstanding
///  • Receivables  : GL-true aging buckets + open items
///  • Visits       : recent field visits (+ link into full history)
///
/// Receivables are wired to the SAME backend as the Customer Aging report
/// (`rpc_customer_aging` / `rpc_customer_aging_detail`, all-branches so the
/// total ties to the GL 1210 balance). We call those org-wide RPCs and filter
/// to this one customer client-side rather than inventing a parallel calc.
class Customer360Screen extends ConsumerStatefulWidget {
  final Map<String, dynamic> customer;
  const Customer360Screen({super.key, required this.customer});

  @override
  ConsumerState<Customer360Screen> createState() => _Customer360ScreenState();
}

class _Customer360ScreenState extends ConsumerState<Customer360Screen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;

  bool _loadingAr = true;
  String? _arError;

  // GL-true aging. current = total - b1 - b2 - b3 - b4 (so credit/overpaid
  // balances, which carry no open debits, are reflected in `current`).
  double _current = 0, _b1 = 0, _b2 = 0, _b3 = 0, _b4 = 0, _arTotal = 0;
  final List<Map<String, dynamic>> _openItems = [];

  bool _loadingVisits = true;
  List<Map<String, dynamic>> _visits = [];

  bool _loadingIntel = true;
  List<Map<String, dynamic>> _placement = [];
  List<Map<String, dynamic>> _competitors = [];
  // Full audit history for this shop (trend + SKU timeline grid).
  List<Map<String, dynamic>> _paHistory = []; // {pid, present, at}

  bool _loadingActs = true;
  List<Map<String, dynamic>> _activities = [];
  List<Map<String, dynamic>> _orgUsers = [];
  Map<String, String> _userNames = {};

  bool _loadingComplaints = true;
  List<Map<String, dynamic>> _complaints = [];

  // Per-customer price list (central record of agreed / suggested prices).
  bool _loadingPrices = true;
  List<Map<String, dynamic>> _prices = []; // {id, product_id, name, sku, price, note}
  List<Map<String, dynamic>> _priceProducts = []; // product catalog for the picker
  final _priceSearchCtrl = TextEditingController();
  String _priceQuery = '';
  bool _useOnInvoice = false; // apply this price list to the customer's invoices
  bool _instantIncentive = false; // gets the incentive on the invoice, so not eligible for the month-end incentive
  String _instantInfo = ''; // who changed it, and when
  int _incPending = 0; // unsupervised changes of the switch (admins only), shown on the tab

  // Manufacturing jobs — only shown when the Production module is enabled.
  bool _showJobs = false;
  bool _loadingJobs = true;
  List<Map<String, dynamic>> _jobs = [];
  Map<String, String> _jobProductNames = {};

  bool _targetsEnabled = false;
  bool _loadingTarget = true;
  double _target = 0;
  double _achieved = 0;

  // Routes this customer sits on + the salesperson assigned to each.
  bool _loadingRoutes = true;
  List<Map<String, String>> _custRoutes = []; // {name, salesperson}

  // Edits / field locations waiting for a supervisor.
  CustomerReviews _reviews = CustomerReviews.empty;
  // Other active customers saved at this exact spot (SQL 407).
  List<Map<String, dynamic>> _sameLoc = [];

  Future<void> _loadSameLocation() async {
    final lat = (widget.customer['latitude'] as num?)?.toDouble();
    final lng = (widget.customer['longitude'] as num?)?.toDouble();
    final org = ref.read(currentUserProvider)?.orgId;
    if (lat == null || lng == null || org == null) return;
    try {
      final r = await Supabase.instance.client.rpc('customer_location_duplicates', params: {
        'p_org_id': org, 'p_lat': lat, 'p_lng': lng, 'p_exclude_id': _customerId,
      });
      final list = List<Map<String, dynamic>>.from(r as List).where((x) => x['is_active'] != false).toList();
      if (mounted) setState(() => _sameLoc = list);
    } catch (_) {}
  }
  final _locationKey = GlobalKey();

  Future<void> _loadReviews({bool scroll = false}) async {
    final r = await CustomerReviews.load(_customerId, ref.read(currentUserProvider));
    if (!mounted) return;
    setState(() => _reviews = r);
    if (scroll && r.location.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final ctx = _locationKey.currentContext;
        if (ctx != null) Scrollable.ensureVisible(ctx, duration: const Duration(milliseconds: 400), alignment: 0.1);
      });
    }
  }

  Widget _locHistoryButton(double? lat, double? lng) => IconButton(
        tooltip: 'Location history',
        icon: const Icon(Icons.history, size: 18, color: AppTheme.primary),
        onPressed: () => showLocationLifecycle(context,
            customerId: _customerId, shopName: _shopName, currentLat: lat, currentLng: lng),
      );

  /// After a Supervise / Revert: fresh customer row + reviews.
  Future<void> _afterReview() async {
    try {
      final fresh = await Supabase.instance.client.from('customers').select().eq('id', _customerId).single();
      widget.customer..clear()..addAll(Map<String, dynamic>.from(fresh));
    } catch (_) {}
    await _loadReviews();
  }

  final _money = NumberFormat('#,##0');
  final MoneyFmt _money2 = const MoneyFmt();

  String get _customerId => widget.customer['id'] as String;
  String get _shopName => (widget.customer['shop_name'] as String?) ?? '';
  String? get _code => widget.customer['code'] as String?;

  @override
  void initState() {
    super.initState();
    _showJobs = ref.read(accessSyncProvider)?.hasModule('production') ?? false;
    _tabs = TabController(length: _showJobs ? 8 : 7, vsync: this);
    _loadAr();
    _loadSameLocation();
    _loadVisits();
    _loadIntel();
    _loadActivities();
    _loadComplaints();
    _loadPrices();
    _loadTarget();
    _loadRoutes();
    if (_showJobs) _loadJobs();
    _loadReviews(scroll: true);
  }

  @override
  void dispose() {
    _tabs.dispose();
    _priceSearchCtrl.dispose();
    super.dispose();
  }

  void _refresh() {
    _loadAr();
    _loadVisits();
    _loadIntel();
    _loadActivities();
    _loadComplaints();
    _loadTarget();
    _loadRoutes();
    if (_showJobs) _loadJobs();
    _loadReviews();
  }

  Future<void> _loadJobs() async {
    setState(() => _loadingJobs = true);
    try {
      final client = Supabase.instance.client;
      final orgId = ref.read(currentUserProvider)?.orgId;
      final rows = await client
          .from('job_cards')
          .select(
              'id, job_number, product_id, status, priority, planned_qty, is_open_ended, voucher_date, created_at, notes')
          .eq('org_id', orgId as Object)
          .eq('customer_id', _customerId)
          .order('created_at', ascending: false);
      final jobs = List<Map<String, dynamic>>.from(rows as List);
      final pids = jobs
          .map((j) => j['product_id'] as String?)
          .where((e) => e != null)
          .cast<String>()
          .toSet()
          .toList();
      final names = <String, String>{};
      if (pids.isNotEmpty) {
        final prods = await client
            .from('products')
            .select('id, name')
            .inFilter('id', pids);
        for (final p in (prods as List)) {
          names[p['id'] as String] = (p['name'] as String?) ?? '';
        }
      }
      if (!mounted) return;
      setState(() {
        _jobs = jobs;
        _jobProductNames = names;
        _loadingJobs = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loadingJobs = false);
    }
  }

  Future<void> _loadRoutes() async {
    setState(() => _loadingRoutes = true);
    try {
      final client = Supabase.instance.client;
      final stops = await client
          .from('route_stops')
          .select('route_id')
          .eq('customer_id', _customerId);
      final routeIds =
          {for (final s in stops) s['route_id'] as String}.toList();
      final result = <Map<String, String>>[];
      if (routeIds.isNotEmpty) {
        final routes = await client
            .from('sales_routes')
            .select('id, name, is_active')
            .inFilter('id', routeIds)
            .order('name');
        final assigns = await client
            .from('route_assignments')
            .select('route_id, user_id')
            .inFilter('route_id', routeIds);
        final userIds =
            {for (final a in assigns) a['user_id'] as String}.toList();
        final nameById = <String, String>{};
        if (userIds.isNotEmpty) {
          final us = await client
              .from('users')
              .select('id, name')
              .inFilter('id', userIds);
          for (final u in us) {
            nameById[u['id'] as String] = (u['name'] as String?) ?? '—';
          }
        }
        final spByRoute = <String, List<String>>{};
        for (final a in assigns) {
          spByRoute
              .putIfAbsent(a['route_id'] as String, () => [])
              .add(nameById[a['user_id'] as String] ?? '—');
        }
        for (final r in routes) {
          final rid = r['id'] as String;
          final active = r['is_active'] as bool? ?? true;
          result.add({
            'name': '${r['name'] as String? ?? '—'}${active ? '' : ' (inactive)'}',
            'salesperson': (spByRoute[rid] ?? const []).isEmpty
                ? 'Unassigned'
                : spByRoute[rid]!.join(', '),
          });
        }
      }
      if (!mounted) return;
      setState(() {
        _custRoutes = result;
        _loadingRoutes = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loadingRoutes = false);
    }
  }

  Future<void> _loadTarget() async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) {
      setState(() => _loadingTarget = false);
      return;
    }
    try {
      final client = Supabase.instance.client;
      final tgl = await client.from('app_config').select('value')
          .eq('org_id', orgId)
          .eq('key', 'org.customer_targets_enabled').maybeSingle();
      final on = (tgl?['value'] as String?) == 'true';
      if (!on) {
        if (mounted) {
          setState(() {
          _targetsEnabled = false;
          _loadingTarget = false;
        });
        }
        return;
      }
      final rows = await client.rpc('rpc_customer_target_achievement',
          params: {'p_org_id': orgId, 'p_customer_id': _customerId}) as List;
      double target = 0, achieved = 0;
      if (rows.isNotEmpty) {
        final r = rows.first as Map;
        target = (r['monthly_sale_target'] as num?)?.toDouble() ?? 0;
        achieved = (r['achieved'] as num?)?.toDouble() ?? 0;
      }
      if (!mounted) return;
      setState(() {
        _targetsEnabled = true;
        _target = target;
        _achieved = achieved;
        _loadingTarget = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loadingTarget = false);
    }
  }

  Future<void> _loadComplaints() async {
    setState(() => _loadingComplaints = true);
    try {
      final rows = await Supabase.instance.client
          .from('crm_complaints')
          .select()
          .eq('customer_id', _customerId)
          .order('created_at', ascending: false);
      if (!mounted) return;
      setState(() {
        _complaints = List<Map<String, dynamic>>.from(rows);
        _loadingComplaints = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _complaints = [];
        _loadingComplaints = false;
      });
    }
  }

  int get _openComplaints => _complaints
      .where((c) => (c['status'] as String?) == 'open' || (c['status'] as String?) == 'in_progress')
      .length;

  // ── Per-customer price list ───────────────────────────────────────────────
  Future<void> _loadPrices() async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) { if (mounted) setState(() => _loadingPrices = false); return; }
    if (mounted) setState(() => _loadingPrices = true);
    try {
      final client = Supabase.instance.client;
      List rows = const [];
      try {
        rows = await client.from('customer_price_list')
            .select('id, product_id, price, note, updated_at')
            .eq('org_id', orgId).eq('customer_id', _customerId);
      } catch (_) {/* table may predate migration 263 */}
      try {
        final pref = await client.from('customer_price_prefs')
            .select('use_on_invoice').eq('org_id', orgId).eq('customer_id', _customerId).maybeSingle();
        _useOnInvoice = (pref?['use_on_invoice'] as bool?) ?? false;
      } catch (_) {/* prefs table may predate migration 266 */}
      try {
        final ip = await client.from('customer_incentive_prefs')
            .select('instant_incentive, updated_by_name, updated_at').eq('customer_id', _customerId).maybeSingle();
        _instantIncentive = (ip?['instant_incentive'] as bool?) ?? false;
        final at = DateTime.tryParse('${ip?['updated_at'] ?? ''}')?.toLocal();
        _instantInfo = ip == null || at == null ? '' : 'Last changed by ${ip['updated_by_name'] ?? 'someone'} on ${DateFormat('dd MMM yyyy, HH:mm').format(at)}';
      } catch (_) {/* needs SQL 535 */}
      await _loadIncPending();
      // Product catalog (for names + the picker). Loaded once.
      if (_priceProducts.isEmpty) {
        final prods = await client.from('products')
            .select('id, name, sku, base_uom_id').eq('org_id', orgId).eq('is_active', true).limit(5000);
        _priceProducts = List<Map<String, dynamic>>.from(prods);
      }
      final pById = {for (final p in _priceProducts) p['id'] as String: p};
      final list = <Map<String, dynamic>>[];
      for (final r in rows) {
        final m = Map<String, dynamic>.from(r as Map);
        final p = pById[m['product_id']];
        list.add({
          'id': m['id'],
          'product_id': m['product_id'],
          'name': (p?['name'] as String?) ?? (m['product_id'] as String? ?? '—'),
          'sku': (p?['sku'] as String?) ?? '',
          'price': (m['price'] as num?)?.toDouble() ?? 0,
          'note': (m['note'] as String?) ?? '',
        });
      }
      list.sort((a, b) => '${a['name']}'.toLowerCase().compareTo('${b['name']}'.toLowerCase()));
      if (!mounted) return;
      setState(() { _prices = list; _loadingPrices = false; });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadingPrices = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not load price list: $e')));
    }
  }

  Future<void> _savePrice({required String productId, required double price, required String note, String? existingId}) async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) return;
    final userId = ref.read(currentUserProvider)?.id;
    final client = Supabase.instance.client;
    try {
      final nowIso = DateTime.now().toUtc().toIso8601String();
      await client.from('customer_price_list').upsert({
        'id': existingId ?? 'cpl_${DateTime.now().microsecondsSinceEpoch}',
        'org_id': orgId, 'customer_id': _customerId, 'product_id': productId,
        'price': price, 'note': note.isEmpty ? null : note,
        'updated_at': nowIso, 'updated_by': userId,
      }, onConflict: 'org_id,customer_id,product_id');
      // Append to price history (best-effort; table added in migration 265).
      try {
        await client.from('customer_price_history').insert({
          'id': 'cph_${DateTime.now().microsecondsSinceEpoch}',
          'org_id': orgId, 'customer_id': _customerId, 'product_id': productId,
          'price': price, 'note': note.isEmpty ? null : note,
          'changed_at': nowIso, 'changed_by': userId,
          'changed_by_name': ref.read(currentUserProvider)?.name,
        });
      } catch (_) {/* history table may predate migration 265 */}
      await _loadPrices();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Save failed: $e')));
    }
  }

  Future<void> _deletePrice(String id) async {
    try {
      await Supabase.instance.client.from('customer_price_list').delete().eq('id', id);
      await _loadPrices();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Delete failed: $e')));
    }
  }

  Future<void> _saveUseOnInvoice(bool v) async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) return;
    final prev = _useOnInvoice;
    setState(() => _useOnInvoice = v);
    try {
      await Supabase.instance.client.from('customer_price_prefs').upsert({
        'org_id': orgId, 'customer_id': _customerId, 'use_on_invoice': v,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
        'updated_by': ref.read(currentUserProvider)?.id,
      }, onConflict: 'customer_id');
    } catch (e) {
      if (!mounted) return;
      setState(() => _useOnInvoice = prev); // revert on failure
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not save setting: $e')));
    }
  }

  Future<void> _loadIncPending() async {
    if (!_isAdminUser) return;
    try {
      final r = await Supabase.instance.client.from('customer_incentive_log').select('id')
          .eq('customer_id', _customerId).filter('supervised_at', 'is', null);
      if (mounted) setState(() => _incPending = (r as List).length);
    } catch (_) {}
    ref.invalidate(customerSupervisePendingProvider); // the menu badge follows
  }

  bool get _isAdminUser {
    final r = ref.read(currentUserProvider)?.role;
    return r == WebUserRole.admin || r == WebUserRole.masterAdmin || r == WebUserRole.superAdmin;
  }

  Future<void> _saveInstantIncentive(bool v) async {
    final u = ref.read(currentUserProvider);
    if (u?.orgId == null) return;
    String? reason;
    if (!v) {
      // Switching off needs a reason (kept in the change log for the admins to review).
      final ctrl = TextEditingController();
      reason = await showDialog<String>(
        context: context,
        builder: (ctx) {
          String? err;
          return StatefulBuilder(builder: (ctx, setD) => AlertDialog(
            title: const Text('Turn off Instant incentive customer?'),
            content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('From the next order, this customer\u2019s lines count toward the month-end incentive again.', style: TextStyle(fontSize: 12.5)),
              const SizedBox(height: 10),
              TextField(
                controller: ctrl, autofocus: true, minLines: 2, maxLines: 4,
                decoration: InputDecoration(labelText: 'Why is this customer being changed? *', border: const OutlineInputBorder(), errorText: err),
              ),
            ]),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
              FilledButton(
                onPressed: () {
                  final t = ctrl.text.trim();
                  if (t.isEmpty) { setD(() => err = 'A reason is required'); return; }
                  Navigator.pop(ctx, t);
                },
                child: const Text('Turn off'),
              ),
            ],
          ));
        },
      );
      if (reason == null) return; // cancelled
    }
    final prev = _instantIncentive, prevInfo = _instantInfo;
    final now = DateTime.now();
    try {
      // The log row goes in first: no log, no change.
      await Supabase.instance.client.from('customer_incentive_log').insert({
        'org_id': u!.orgId, 'customer_id': _customerId, 'action': v ? 'on' : 'off',
        'reason': reason, 'changed_by': u.id, 'changed_by_name': u.name,
      });
      setState(() {
        _instantIncentive = v;
        _instantInfo = 'Last changed by ${u.name} on ${DateFormat('dd MMM yyyy, HH:mm').format(now)}';
      });
      await Supabase.instance.client.from('customer_incentive_prefs').upsert({
        'org_id': u.orgId, 'customer_id': _customerId, 'instant_incentive': v,
        'updated_at': now.toUtc().toIso8601String(),
        'updated_by': u.id, 'updated_by_name': u.name,
      }, onConflict: 'customer_id');
      await _loadIncPending();
    } catch (e) {
      if (!mounted) return;
      setState(() { _instantIncentive = prev; _instantInfo = prevInfo; });
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not save setting: $e')));
    }
  }

  Future<void> _showIncentiveHistory() async {
    final client = Supabase.instance.client;
    List<Map<String, dynamic>> rows = [];
    Future<void> load() async {
      final r = await client.from('customer_incentive_log').select().eq('customer_id', _customerId).order('changed_at', ascending: false);
      rows = List<Map<String, dynamic>>.from(r as List);
    }
    try { await load(); } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not load history: $e')));
      return;
    }
    if (!mounted) return;
    final fmt = DateFormat('dd MMM yyyy, HH:mm');
    String at(dynamic v) { final d = DateTime.tryParse('$v')?.toLocal(); return d == null ? '' : fmt.format(d); }
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setD) => AlertDialog(
        title: const Text('Instant incentive: change history'),
        content: SizedBox(
          width: 520,
          child: rows.isEmpty
              ? const Text('No changes recorded yet.')
              : ListView(shrinkWrap: true, children: [
                  for (final r in rows)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text('${r['action'] == 'on' ? 'Turned ON' : 'Turned OFF'}  ·  ${at(r['changed_at'])}  ·  ${r['changed_by_name'] ?? ''}',
                            style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700)),
                        if ('${r['reason'] ?? ''}'.isNotEmpty) Text('Reason: ${r['reason']}', style: const TextStyle(fontSize: 12.5)),
                        if (r['supervised_at'] != null)
                          Text('Supervised by ${r['supervised_by_name'] ?? 'admin'} on ${at(r['supervised_at'])}',
                              style: const TextStyle(fontSize: 11.5, color: Color(0xFF166534)))
                        else if (_isAdminUser)
                          TextButton.icon(
                            style: TextButton.styleFrom(padding: EdgeInsets.zero, minimumSize: const Size(0, 28)),
                            icon: const Icon(Icons.verified_user_outlined, size: 15),
                            label: const Text('Mark as supervised'),
                            onPressed: () async {
                              final u = ref.read(currentUserProvider);
                              try {
                                await client.from('customer_incentive_log').update({
                                  'supervised_by': u?.id, 'supervised_by_name': u?.name,
                                  'supervised_at': DateTime.now().toUtc().toIso8601String(),
                                }).eq('id', r['id']);
                                await load();
                                setD(() {});
                                await _loadIncPending();
                              } catch (e) {
                                if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not supervise: $e')));
                              }
                            },
                          )
                        else
                          const Text('Awaiting admin supervision', style: TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
                      ]),
                    ),
                ]),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
      )),
    );
  }

  Future<void> _priceDialog({Map<String, dynamic>? existing}) async {
    String? productId = existing?['product_id'] as String?;
    String productLabel = existing != null
        ? '${existing['name']}${(existing['sku'] as String? ?? '').isNotEmpty ? '  (${existing['sku']})' : ''}'
        : '';
    final priceCtrl = TextEditingController(text: existing != null ? _fmtNum((existing['price'] as num?)?.toDouble() ?? 0) : '');
    final noteCtrl = TextEditingController(text: (existing?['note'] as String?) ?? '');
    final isEdit = existing != null;

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setS) => AlertDialog(
        title: Text(isEdit ? 'Edit price' : 'Add price'),
        content: SizedBox(width: 380, child: Column(mainAxisSize: MainAxisSize.min, children: [
          InkWell(
            onTap: isEdit ? null : () async {
              final p = await pickProduct(ctx, _priceProducts, title: 'Select product');
              if (p == null || p.isEmpty) return;
              setS(() { productId = p['id'] as String?; productLabel = '${p['name']}${(p['sku'] as String? ?? '').isNotEmpty ? '  (${p['sku']})' : ''}'; });
            },
            child: InputDecorator(
              decoration: InputDecoration(
                labelText: 'Product', isDense: true, border: const OutlineInputBorder(),
                suffixIcon: isEdit ? null : const Icon(Icons.search, size: 18)),
              child: Text(productLabel.isEmpty ? 'Select product' : productLabel,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: productLabel.isEmpty ? AppTheme.textSecondary : null)),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: priceCtrl,
            decoration: const InputDecoration(labelText: 'Suggested price', isDense: true, border: OutlineInputBorder(), prefixText: 'Rs '),
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
          ),
          const SizedBox(height: 12),
          TextField(
            controller: noteCtrl,
            decoration: const InputDecoration(labelText: 'Note (optional)', isDense: true, border: OutlineInputBorder()),
          ),
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            onPressed: () {
              if (productId == null) { ScaffoldMessenger.of(ctx).showSnackBar(const SnackBar(content: Text('Pick a product'))); return; }
              final price = double.tryParse(priceCtrl.text.trim()) ?? 0;
              Navigator.pop(ctx);
              _savePrice(productId: productId!, price: price, note: noteCtrl.text.trim(), existingId: existing?['id'] as String?);
            },
            child: const Text('Save'),
          ),
        ],
      )),
    );
  }

  String _fmtNum(double v) => v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2);

  PriceListDoc _buildPriceDoc() {
    final now = DateTime.now();
    return PriceListDoc(
      docTitle: 'Customer Price List',
      orgName: ref.read(currentUserProvider)?.orgName ?? 'Opstation',
      partyLabel: 'Customer',
      partyName: _shopName,
      priceLabel: 'Suggested Price',
      genTime: DateFormat(orgTime('d MMM y · h:mm a')).format(now),
      rows: [
        for (final r in _prices)
          PriceListRow(
            '${r['name']}',
            '${r['sku'] ?? ''}',
            '${r['note'] ?? ''}',
            'Rs. ${money((r['price'] as num?)?.toDouble() ?? 0)}',
          ),
      ],
      fileBase: 'PriceList_${_shopName.replaceAll(RegExp(r'[^A-Za-z0-9]+'), '_')}_${DateFormat('yyyyMMdd').format(now)}',
    );
  }

  Future<void> _printPriceList() async {
    try {
      await printPriceListPdf(_buildPriceDoc());
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Print failed: $e')));
    }
  }

  Future<void> _sharePriceList() async {
    try {
      await sharePriceListPdf(_buildPriceDoc());
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Share failed: $e')));
    }
  }

  // Price lifecycle for one SKU: the full timeline of prices we've recorded.
  Future<void> _priceHistoryDialog(String productId, String name) async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) return;
    List<Map<String, dynamic>> hist = [];
    try {
      final rows = await Supabase.instance.client
          .from('customer_price_history')
          .select('price, note, changed_at, changed_by_name')
          .eq('org_id', orgId).eq('customer_id', _customerId).eq('product_id', productId)
          .order('changed_at', ascending: false).limit(200);
      hist = List<Map<String, dynamic>>.from(rows);
    } catch (_) {/* history table may predate migration 265 */}
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          const Text('Price history', style: TextStyle(fontSize: 16)),
          Text(name, style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary, fontWeight: FontWeight.w400)),
        ]),
        content: SizedBox(
          width: 420,
          child: hist.isEmpty
              ? const Padding(padding: EdgeInsets.symmetric(vertical: 12),
                  child: Text('No history yet. Price changes are recorded from now on.',
                      style: TextStyle(color: AppTheme.textSecondary)))
              : ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 360),
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: hist.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, i) {
                      final h = hist[i];
                      final at = DateTime.tryParse('${h['changed_at']}')?.toLocal();
                      final note = (h['note'] as String? ?? '');
                      final who = (h['changed_by_name'] as String? ?? '');
                      final isLatest = i == 0;
                      return ListTile(
                        dense: true,
                        leading: Icon(isLatest ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                            size: 16, color: isLatest ? AppTheme.primary : AppTheme.textSecondary),
                        title: Text('Rs. ${money((h['price'] as num?)?.toDouble() ?? 0)}',
                            style: TextStyle(fontWeight: FontWeight.w700,
                                color: isLatest ? AppTheme.primary : null)),
                        subtitle: Text([
                          if (at != null) DateFormat(orgTime('d MMM y · h:mm a')).format(at),
                          if (who.isNotEmpty) 'by $who',
                          if (note.isNotEmpty) note,
                        ].join('  ·  '), style: const TextStyle(fontSize: 12)),
                      );
                    },
                  ),
                ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
      ),
    );
  }

  Widget _priceListTab() {
    if (_loadingPrices) {
      return const Center(child: Padding(padding: EdgeInsets.all(48), child: CircularProgressIndicator()));
    }
    final q = _priceQuery.trim().toLowerCase();
    final shown = q.isEmpty
        ? _prices
        : _prices.where((r) => '${r['name']} ${r['sku']} ${r['note']}'.toLowerCase().contains(q)).toList();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
        child: Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          runSpacing: 4,
          children: [
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: _narrow ? double.infinity : 520),
              child: Text('Agreed / suggested prices for $_shopName',
                  style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary)),
            ),
            Row(mainAxisSize: MainAxisSize.min, children: [
              IconButton(
                tooltip: 'Print / Save PDF',
                icon: const Icon(Icons.print_outlined, size: 20),
                onPressed: _prices.isEmpty ? null : _printPriceList,
              ),
              IconButton(
                tooltip: 'Share PDF',
                icon: const Icon(Icons.share_outlined, size: 20),
                onPressed: _prices.isEmpty ? null : _sharePriceList,
              ),
              const SizedBox(width: 4),
              FilledButton.icon(
                onPressed: () => _priceDialog(),
                icon: const Icon(Icons.add, size: 16),
                label: const Text('Add price'),
              ),
            ]),
          ],
        ),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 4),
        child: SwitchListTile(
          value: _useOnInvoice,
          onChanged: _saveUseOnInvoice,
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 8),
          title: const Text('Use these prices on this customer’s invoices',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          subtitle: const Text(
              'When on, a new invoice line for this customer auto-fills the agreed price (still editable).',
              style: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
        ),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 4),
        child: SwitchListTile(
          value: _instantIncentive,
          onChanged: _saveInstantIncentive,
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 8),
          title: Row(mainAxisSize: MainAxisSize.min, children: [
            const Text('Instant incentive customer', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
            if (_incPending > 0) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
                decoration: BoxDecoration(color: AppTheme.danger, borderRadius: BorderRadius.circular(10)),
                child: Text('$_incPending to supervise', style: const TextStyle(fontSize: 10.5, color: Colors.white, fontWeight: FontWeight.w800)),
              ),
            ],
          ]),
          subtitle: Text(
              'This customer gets their incentive on the invoice, so they are not eligible for the month-end incentive.'
              '${_instantInfo.isEmpty ? '' : '\n$_instantInfo'}',
              style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
        ),
      ),
      Padding(
        padding: const EdgeInsets.only(left: 16),
        child: Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            style: TextButton.styleFrom(padding: EdgeInsets.zero, minimumSize: const Size(0, 28)),
            onPressed: _showIncentiveHistory,
            icon: const Icon(Icons.history, size: 15),
            label: Text(_incPending > 0 ? 'Change history · $_incPending waiting for supervision' : 'Change history',
                style: TextStyle(fontSize: 12, color: _incPending > 0 ? AppTheme.danger : null, fontWeight: _incPending > 0 ? FontWeight.w700 : null)),
          ),
        ),
      ),
      if (_prices.isNotEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
          child: TextField(
            controller: _priceSearchCtrl,
            onChanged: (v) => setState(() => _priceQuery = v),
            decoration: InputDecoration(
              isDense: true,
              hintText: 'Search product, SKU or note',
              prefixIcon: const Icon(Icons.search, size: 18),
              suffixIcon: _priceQuery.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.clear, size: 18),
                      onPressed: () { _priceSearchCtrl.clear(); setState(() => _priceQuery = ''); }),
              border: const OutlineInputBorder(),
              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            ),
          ),
        ),
      const Divider(height: 1),
      Expanded(
        child: _prices.isEmpty
            ? const Center(child: Text('No prices set for this customer yet.\nUse "Add price" to record agreed prices per product.',
                textAlign: TextAlign.center, style: TextStyle(color: AppTheme.textSecondary)))
            : shown.isEmpty
              ? const Center(child: Text('No products match your search.',
                  style: TextStyle(color: AppTheme.textSecondary)))
              : ListView.separated(
                itemCount: shown.length,
                separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (_, i) {
                  final r = shown[i];
                  final note = (r['note'] as String? ?? '');
                  if (_narrow) {
                    // Phone: price + actions on their own row under the name.
                    return InkWell(
                      onTap: () => _priceHistoryDialog(r['product_id'] as String, '${r['name']}'),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(14, 10, 6, 4),
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text('${r['name']}',
                              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14)),
                          const SizedBox(height: 2),
                          Text([
                            if ('${r['sku'] ?? ''}'.isNotEmpty) '${r['sku']}',
                            if (note.isNotEmpty) note,
                          ].join('  ·  '),
                              style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                          Row(children: [
                            Text('Rs. ${money((r['price'] as num?)?.toDouble() ?? 0)}',
                                style: const TextStyle(
                                    fontWeight: FontWeight.w800, fontSize: 15, color: AppTheme.primary)),
                            const Spacer(),
                            IconButton(
                                visualDensity: VisualDensity.compact,
                                icon: const Icon(Icons.history, size: 18),
                                tooltip: 'Price history',
                                onPressed: () => _priceHistoryDialog(r['product_id'] as String, '${r['name']}')),
                            IconButton(
                                visualDensity: VisualDensity.compact,
                                icon: const Icon(Icons.edit_outlined, size: 18),
                                onPressed: () => _priceDialog(existing: r)),
                            IconButton(
                                visualDensity: VisualDensity.compact,
                                icon: const Icon(Icons.delete_outline, size: 18, color: AppTheme.danger),
                                onPressed: () => _deletePrice(r['id'] as String)),
                          ]),
                        ]),
                      ),
                    );
                  }
                  return ListTile(
                    onTap: () => _priceHistoryDialog(r['product_id'] as String, '${r['name']}'),
                    title: Text('${r['name']}', style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14)),
                    subtitle: Text([
                      if ('${r['sku'] ?? ''}'.isNotEmpty) '${r['sku']}',
                      if (note.isNotEmpty) note,
                      'Tap for price history',
                    ].join('  ·  '), style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                    trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                      Text('Rs. ${money((r['price'] as num?)?.toDouble() ?? 0)}',
                          style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15, color: AppTheme.primary)),
                      IconButton(icon: const Icon(Icons.history, size: 18), tooltip: 'Price history',
                          onPressed: () => _priceHistoryDialog(r['product_id'] as String, '${r['name']}')),
                      IconButton(icon: const Icon(Icons.edit_outlined, size: 18), onPressed: () => _priceDialog(existing: r)),
                      IconButton(icon: const Icon(Icons.delete_outline, size: 18, color: AppTheme.danger),
                          onPressed: () => _deletePrice(r['id'] as String)),
                    ]),
                  );
                },
              ),
      ),
    ]);
  }

  Widget _jobsTab() {
    if (_loadingJobs) {
      return const Center(child: Padding(padding: EdgeInsets.all(48), child: CircularProgressIndicator()));
    }
    if (_jobs.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(48),
          child: Text('No manufacturing jobs for this customer.',
              style: TextStyle(color: AppTheme.textSecondary)),
        ),
      );
    }
    int cnt(String s) => _jobs.where((j) => (j['status'] as String? ?? 'queued') == s).length;
    final open = cnt('queued') + cnt('in_progress');
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        // Status roll-up
        Wrap(spacing: 8, runSpacing: 8, children: [
          _jobStat('Total', _jobs.length, AppTheme.primary),
          _jobStat('Queued', cnt('queued'), AppTheme.warning),
          _jobStat('In progress', cnt('in_progress'), const Color(0xFF06B6D4)),
          _jobStat('Completed', cnt('completed'), AppTheme.success),
          if (cnt('cancelled') > 0) _jobStat('Cancelled', cnt('cancelled'), AppTheme.textSecondary),
        ]),
        const SizedBox(height: 8),
        Text('$open open job${open == 1 ? "" : "s"} for this customer',
            style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
        const SizedBox(height: 12),
        for (final j in _jobs) _jobRow(j),
      ],
    );
  }

  Widget _jobStat(String label, int n, Color c) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: c.withOpacity(0.08),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: c.withOpacity(0.25)),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text('$n', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: c)),
          const SizedBox(width: 6),
          Text(label, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
        ]),
      );

  Widget _jobRow(Map<String, dynamic> j) {
    final status = (j['status'] as String?) ?? 'queued';
    final product = _jobProductNames[j['product_id']] ?? '(product)';
    final openEnded = (j['is_open_ended'] as bool?) ?? false;
    final qty = openEnded ? null : j['planned_qty'];
    final created = j['voucher_date'] != null
        ? DateFormat('d MMM y').format(DateTime.parse('${j['voucher_date']}').toLocal())
        : (j['created_at'] != null
            ? DateFormat('d MMM y').format(DateTime.parse(j['created_at'] as String).toLocal())
            : '');
    Color sc;
    switch (status) {
      case 'completed': sc = AppTheme.success; break;
      case 'in_progress': sc = const Color(0xFF06B6D4); break;
      case 'cancelled': sc = AppTheme.textSecondary; break;
      default: sc = AppTheme.warning;
    }
    final statusLabel = status == 'in_progress' ? 'In progress' : (status.isEmpty ? 'Queued' : status[0].toUpperCase() + status.substring(1));
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppTheme.border),
      ),
      child: Row(children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text((j['job_number'] as String?) ?? '(no number)',
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
            const SizedBox(height: 2),
            Text(product,
                style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary),
                maxLines: 2, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 2),
            Text([
              if (openEnded) 'Open-ended' else if (qty != null) 'Qty ${qty is num ? _money.format(qty) : qty}',
              if (created.isNotEmpty) created,
            ].join(' · '), style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
          ]),
        ),
        const SizedBox(width: 8),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(color: sc.withOpacity(0.12), borderRadius: BorderRadius.circular(20)),
          child: Text(statusLabel, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: sc)),
        ),
      ]),
    );
  }

  Widget _complaintsTab() {
    if (_loadingComplaints) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_complaints.isEmpty) {
      return const Center(
          child: Text('No complaints logged.',
              style: TextStyle(color: AppTheme.textSecondary)));
    }
    return ListView.separated(
      padding: const EdgeInsets.all(16),
      itemCount: _complaints.length,
      separatorBuilder: (_, __) => const SizedBox(height: 8),
      itemBuilder: (_, i) {
        final c = _complaints[i];
        final status = (c['status'] as String?) ?? 'open';
        final open = status == 'open' || status == 'in_progress';
        final created = DateTime.tryParse('${c['created_at']}');
        return Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppTheme.border),
          ),
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Expanded(
                  child: Text(c['subject'] as String? ?? '',
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: (open ? AppTheme.warning : AppTheme.success).withOpacity(0.12),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(status,
                      style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: open ? AppTheme.warning : AppTheme.success)),
                ),
              ]),
              if ((c['description'] as String?)?.isNotEmpty == true) ...[
                const SizedBox(height: 6),
                Text(c['description'] as String,
                    style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary)),
              ],
              const SizedBox(height: 8),
              Row(children: [
                Text(
                    created == null
                        ? ''
                        : DateFormat(orgTime('d MMM y, h:mm a')).format(created.toLocal()),
                    style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                const Spacer(),
                if (open)
                  TextButton(
                    onPressed: () => _resolveComplaint(c),
                    child: const Text('Mark resolved'),
                  ),
              ]),
            ],
          ),
        );
      },
    );
  }

  Future<void> _resolveComplaint(Map<String, dynamic> c) async {
    final noteCtrl = TextEditingController();
    Uint8List? bytes;
    String? fileName;
    bool saving = false;
    const bucket = 'retailer-files';

    void pick(StateSetter setS) {
      final input = html.FileUploadInputElement()
        ..accept = 'image/png,image/jpeg,image/webp,application/pdf';
      input.click();
      input.onChange.listen((_) {
        final files = input.files;
        if (files == null || files.isEmpty) return;
        final f = files[0];
        if (f.size > 10 * 1024 * 1024) {
          ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('File too large — max 10 MB')));
          return;
        }
        final reader = html.FileReader();
        reader.readAsArrayBuffer(f);
        reader.onLoad.listen((_) {
          final r = reader.result;
          final data = r is ByteBuffer ? r.asUint8List() : r as Uint8List;
          setS(() {
            bytes = data;
            fileName = f.name;
          });
        });
      });
    }

    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) {
          Future<void> save() async {
            setS(() => saving = true);
            try {
              final client = Supabase.instance.client;
              String? path;
              if (bytes != null && fileName != null) {
                final orgId = ref.read(currentUserProvider)?.orgId ?? 'org';
                final safe =
                    fileName!.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
                path =
                    'complaints/$orgId/${DateTime.now().millisecondsSinceEpoch}_$safe';
                await client.storage.from(bucket).uploadBinary(path, bytes!,
                    fileOptions: const FileOptions(upsert: false));
              }
              await client.from('crm_complaints').update({
                'status': 'resolved',
                'resolved_at': DateTime.now().toUtc().toIso8601String(),
                'resolution_note': noteCtrl.text.trim().isEmpty
                    ? null
                    : noteCtrl.text.trim(),
                'resolution_file_path': path,
              }).eq('id', c['id']);
              if (ctx.mounted) Navigator.of(ctx, rootNavigator: true).pop();
              _loadComplaints();
              _loadActivities(); // linked follow-up auto-closes via trigger
            } catch (e) {
              setS(() => saving = false);
              if (ctx.mounted) {
                ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(
                    content:
                        Text('Failed: ${e.toString().split('\n').first}')));
              }
            }
          }

          return AlertDialog(
            title: const Text('Resolve complaint'),
            content: SizedBox(
              width: 440,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(c['subject'] as String? ?? '',
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                  const SizedBox(height: 12),
                  TextField(
                    controller: noteCtrl,
                    maxLines: 3,
                    decoration: const InputDecoration(
                        labelText: 'Resolution note (optional)',
                        alignLabelWithHint: true),
                  ),
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.attach_file, size: 18),
                    label: Text(
                        fileName == null ? 'Attach file (optional)' : 'Change file'),
                    onPressed: saving ? null : () => pick(setS),
                  ),
                  if (fileName != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(fileName!,
                          style: const TextStyle(fontSize: 12),
                          overflow: TextOverflow.ellipsis),
                    ),
                  const SizedBox(height: 6),
                  const Text(
                    'The retailer is notified when you resolve. Your note rides along.',
                    style:
                        TextStyle(fontSize: 11, color: AppTheme.textSecondary),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                  onPressed: saving
                      ? null
                      : () => Navigator.of(ctx, rootNavigator: true).pop(),
                  child: const Text('Cancel')),
              ElevatedButton(
                onPressed: saving ? null : save,
                child: saving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: Colors.white))
                    : const Text('Resolve'),
              ),
            ],
          );
        },
      ),
    );
  }

  // Quick receipt for this customer: opens the Receipt Voucher form in a dialog
  // (customer already chosen) and posts it. Refreshes the balances afterwards.
  Future<void> _recordPayment() async {
    // Same Record collection dialog as Receipt Vouchers; the "post a CRV" switch needs CRV access.
    final res = await openRecordCollection(context, ref,
        customer: widget.customer, outstanding: _arTotal > 0 ? _arTotal.toDouble() : 0);
    if (res == null || !mounted) return;
    _refresh();
  }

  Future<void> _loadAr() async {
    setState(() {
      _loadingAr = true;
      _arError = null;
    });
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) {
      setState(() {
        _loadingAr = false;
        _arError = 'No organization';
      });
      return;
    }
    try {
      final client = Supabase.instance.client;
      final asOf = DateFormat('yyyy-MM-dd').format(DateTime.now());
      final params = {'p_org_id': orgId, 'p_as_of': asOf};

      // Aggregate buckets + GL-true net per customer (ties to 1210).
      final agg = await client.rpc('rpc_customer_aging', params: params) as List;
      Map mine = const {};
      for (final a in agg) {
        if ((a as Map)['customer_id'] == _customerId) {
          mine = a;
          break;
        }
      }
      final b1 = (mine['b1'] as num?)?.toDouble() ?? 0;
      final b2 = (mine['b2'] as num?)?.toDouble() ?? 0;
      final b3 = (mine['b3'] as num?)?.toDouble() ?? 0;
      final b4 = (mine['b4'] as num?)?.toDouble() ?? 0;
      final net = (mine['total'] as num?)?.toDouble() ?? 0;

      // Open GL lines for the drill-down (best-effort; optional RPC).
      final items = <Map<String, dynamic>>[];
      try {
        final det =
            await client.rpc('rpc_customer_aging_detail', params: params)
                as List;
        for (final d in det) {
          final m = d as Map;
          if (m['customer_id'] != _customerId) continue;
          items.add({
            'voucher_number': (m['reference_number'] as String?) ?? '-',
            'voucher_date':
                DateTime.tryParse('${m['ref_date']}') ?? DateTime.now(),
            'outstanding': (m['open_amt'] as num?)?.toDouble() ?? 0,
            'ageDays': (m['age_days'] as num?)?.toInt() ?? 0,
          });
        }
      } catch (_) {/* detail is optional */}

      items.sort((a, b) => (a['voucher_date'] as DateTime)
          .compareTo(b['voucher_date'] as DateTime));

      setState(() {
        _b1 = b1;
        _b2 = b2;
        _b3 = b3;
        _b4 = b4;
        _arTotal = net;
        _current = net - b1 - b2 - b3 - b4;
        _openItems
          ..clear()
          ..addAll(items);
        _loadingAr = false;
      });
    } catch (e) {
      setState(() {
        _arError = e.toString();
        _loadingAr = false;
      });
    }
  }

  Future<void> _loadVisits() async {
    setState(() => _loadingVisits = true);
    try {
      final res = await Supabase.instance.client
          .from('visits')
          .select()
          .eq('customer_id', _customerId)
          .order('timestamp', ascending: false)
          .limit(10);
      setState(() {
        _visits = List<Map<String, dynamic>>.from(res);
        _loadingVisits = false;
      });
    } catch (_) {
      setState(() {
        _visits = [];
        _loadingVisits = false;
      });
    }
  }

  Future<void> _loadIntel() async {
    setState(() => _loadingIntel = true);
    try {
      final client = Supabase.instance.client;

      // --- Our product placement (latest per product) ---
      final pa = await client
          .from('placement_audit')
          .select('product_id, is_present, surveyed_at')
          .eq('customer_id', _customerId)
          .order('surveyed_at', ascending: false);
      final seenP = <String>{};
      final placement = <Map<String, dynamic>>[];
      final history = <Map<String, dynamic>>[];
      // Auto Pilot: this shop's placements from sales invoices (newest wins).
      final orgIdAp = ref.read(currentUserProvider)?.orgId;
      final apRows = orgIdAp == null
          ? const <Map<String, dynamic>>[]
          : (await autopilotRows(orgIdAp)).where((r) => r['customer_id'] == _customerId).toList();
      for (final r in mergeAutopilot(List<Map<String, dynamic>>.from(pa), apRows)) {
        final pid = r['product_id'] as String?;
        if (pid == null) continue;
        if (r['source'] != 'invoice') {
          history.add({
          'pid': pid,
          'present': r['is_present'] == true,
          'at': r['surveyed_at'] as String?,
        });
        }
        if (!seenP.add(pid)) continue;
        placement.add({
          'product_id': pid,
          'present': r['is_present'] as bool? ?? false,
          'surveyed_at': r['surveyed_at'] as String?,
          'source': r['source'],
          'ref': r['ref'],
        });
      }
      // Product lines: this shop shows only the SKUs of the lines it carries.
      final lineOrg = ref.read(currentUserProvider)?.orgId;
      final lineRules = lineOrg == null ? LineRules.empty : await ProductLinesRepo.loadForCustomer(lineOrg, _customerId);
      final lineOf = <String, String?>{};
      if (placement.isNotEmpty) {
        final pids = placement.map((e) => e['product_id'] as String).toList();
        final prod = await client
            .from('intelligence_products')
            .select(lineRules.isEmpty ? 'id, name, sku_code' : 'id, name, sku_code, line_id')
            .inFilter('id', pids);
        final names = <String, String>{};
        final skus = <String, String?>{};
        for (final p in prod) {
          names[p['id'] as String] = (p['name'] as String?) ?? '—';
          skus[p['id'] as String] = p['sku_code'] as String?;
          lineOf[p['id'] as String] = p['line_id'] as String?;
        }
        for (final e in placement) {
          e['name'] = names[e['product_id']] ?? '(removed product)';
          e['sku'] = skus[e['product_id']];
        }
      }
      if (!lineRules.isEmpty) {
        final group = widget.customer['group_name'] as String?;
        bool applies(String pid) => lineRules.applies(_customerId, group, lineOf[pid]);
        placement.removeWhere((e) => !applies(e['product_id'] as String));
        history.removeWhere((e) => !applies(e['pid'] as String));
      }

      // --- Competitor presence (latest per category) ---
      final cs = await client
          .from('competitor_spotting')
          .select('category_id, brand_name, price, specs, surveyed_at')
          .eq('customer_id', _customerId)
          .order('surveyed_at', ascending: false);
      final seenC = <String>{};
      final comps = <Map<String, dynamic>>[];
      for (final r in cs) {
        final cid = r['category_id'] as String?;
        if (cid == null || !seenC.add(cid)) continue;
        comps.add({
          'category_id': cid,
          'brand': r['brand_name'] as String? ?? '—',
          'price': r['price'],
          'specs': r['specs'] as String?,
          'surveyed_at': r['surveyed_at'] as String?,
        });
      }
      if (comps.isNotEmpty) {
        final cids = comps.map((e) => e['category_id'] as String).toList();
        final cats = await client
            .from('competitor_categories')
            .select('id, name')
            .inFilter('id', cids);
        final cnames = <String, String>{};
        for (final c in cats) {
          cnames[c['id'] as String] = (c['name'] as String?) ?? '—';
        }
        for (final e in comps) {
          e['category'] = cnames[e['category_id']] ?? '(category)';
        }
      }

      if (!mounted) return;
      setState(() {
        _placement = placement;
        _paHistory = history;
        _competitors = comps;
        _loadingIntel = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _placement = [];
        _paHistory = [];
        _competitors = [];
        _loadingIntel = false;
      });
    }
  }

  Future<void> _copy(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('$label copied'),
        duration: const Duration(seconds: 1),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _openMaps(double lat, double lng) async {
    final uri = Uri.parse(
        'https://www.google.com/maps/search/?api=1&query=$lat,$lng');
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  // -------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppTheme.background,
      body: SafeArea(
        child: Column(
          children: [
            _header(),
            Container(
              color: Colors.white,
              child: TabBar(
                controller: _tabs,
                isScrollable: true,
                tabAlignment: TabAlignment.start,
                labelColor: AppTheme.primary,
                unselectedLabelColor: AppTheme.textSecondary,
                indicatorColor: AppTheme.primary,
                labelStyle:
                    const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                tabs: [
                  Tab(
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      const Text('Overview'),
                      if (_reviews.any) ...[
                        const SizedBox(width: 6),
                        Container(width: 8, height: 8,
                            decoration: const BoxDecoration(color: AppTheme.danger, shape: BoxShape.circle)),
                      ],
                    ]),
                  ),
                  const Tab(text: 'Receivables'),
                  const Tab(text: 'Visits'),
                  const Tab(text: 'Intel'),
                  const Tab(text: 'Activities'),
                  Tab(
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      const Text('Complaints'),
                      if (_openComplaints > 0) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                          decoration: BoxDecoration(
                            color: AppTheme.danger,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text('$_openComplaints',
                              style: const TextStyle(
                                  fontSize: 10,
                                  color: Colors.white,
                                  fontWeight: FontWeight.w700)),
                        ),
                      ],
                    ]),
                  ),
                  Tab(
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      const Text('Price List'),
                      if (_incPending > 0) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                          decoration: BoxDecoration(color: AppTheme.danger, borderRadius: BorderRadius.circular(10)),
                          child: Text('$_incPending', style: const TextStyle(fontSize: 10, color: Colors.white, fontWeight: FontWeight.w800)),
                        ),
                      ],
                    ]),
                  ),
                  if (_showJobs) const Tab(text: 'Jobs'),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: TabBarView(
                controller: _tabs,
                children: [
                  _overviewTab(),
                  _receivablesTab(),
                  _visitsTab(),
                  _intelTab(),
                  _activitiesTab(),
                  _complaintsTab(),
                  _priceListTab(),
                  if (_showJobs) _jobsTab(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Phone-width layout switch + side padding used by every tab.
  bool get _narrow => MediaQuery.of(context).size.width < 700;
  double get _pad => _narrow ? 14 : 32;

  Widget _header() {
    return Container(
      color: Colors.white,
      padding: _narrow ? const EdgeInsets.fromLTRB(4, 10, 4, 10) : const EdgeInsets.fromLTRB(20, 16, 32, 16),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: () => Navigator.of(context).pop(),
            tooltip: 'Back',
          ),
          const SizedBox(width: 4),
          CircleAvatar(
            radius: 20,
            backgroundColor: AppTheme.primary.withOpacity(0.12),
            child: Text(
              _shopName.isNotEmpty ? _shopName[0].toUpperCase() : '?',
              style: const TextStyle(
                  color: AppTheme.primary, fontWeight: FontWeight.w800),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_shopName,
                    style: TextStyle(
                        fontSize: _narrow ? 17 : 22, fontWeight: FontWeight.w800),
                    maxLines: _narrow ? 2 : 1,
                    overflow: TextOverflow.ellipsis),
                const SizedBox(height: 2),
                Text(
                  [
                    if (_code != null && _code!.isNotEmpty) _code,
                    if ((widget.customer['category'] as String?)
                            ?.isNotEmpty ??
                        false)
                      widget.customer['category'],
                    if ((widget.customer['group_name'] as String?)
                            ?.isNotEmpty ??
                        false)
                      widget.customer['group_name'],
                  ].whereType<String>().join('  ·  '),
                  style: const TextStyle(
                      fontSize: 13, color: AppTheme.textSecondary),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _refresh,
            tooltip: 'Refresh',
          ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------- Overview

  Widget _overviewTab() {
    final c = widget.customer;
    final lat = (c['latitude'] as num?)?.toDouble();
    final lng = (c['longitude'] as num?)?.toDouble();
    final creditLimit = (c['credit_limit'] as num?)?.toDouble();

    return ListView(
      padding: EdgeInsets.fromLTRB(_pad, 20, _pad, 32),
      children: [
        PendingCustomerChanges(data: _reviews, onDone: _afterReview),
        // Credit vs outstanding — the headline.
        _creditCard(creditLimit),
        if (_targetsEnabled) ...[
          const SizedBox(height: 16),
          _targetCard(),
        ],
        const SizedBox(height: 16),
        _card(
          title: 'Profile',
          icon: Icons.storefront_outlined,
          child: Column(
            children: [
              _infoRow(Icons.person_outline, 'Contact',
                  (c['contact_person'] as String?)?.trim().isNotEmpty == true
                      ? c['contact_person'] as String
                      : '—'),
              _infoRow(
                Icons.phone_outlined,
                'Phone',
                (c['phone'] as String?)?.trim().isNotEmpty == true
                    ? c['phone'] as String
                    : '—',
                onTap: (c['phone'] as String?)?.trim().isNotEmpty == true
                    ? () => _copy(c['phone'] as String, 'Phone')
                    : null,
              ),
              _infoRow(Icons.badge_outlined, 'NTN / GST',
                  (c['ntn_gst'] as String?)?.trim().isNotEmpty == true
                      ? c['ntn_gst'] as String
                      : '—'),
              _infoRow(Icons.home_outlined, 'Address',
                  (c['address'] as String?)?.trim().isNotEmpty == true
                      ? c['address'] as String
                      : '—'),
              _infoRow(
                  Icons.alt_route,
                  _custRoutes.length > 1 ? 'Routes' : 'Route',
                  _loadingRoutes
                      ? '…'
                      : _custRoutes.isEmpty
                          ? 'Not on any route'
                          : _custRoutes.map((r) => r['name']).join(', ')),
              _infoRow(
                  Icons.person_pin_circle_outlined,
                  'Salesperson',
                  _loadingRoutes
                      ? '…'
                      : _custRoutes.isEmpty
                          ? '—'
                          : _custRoutes
                              .map((r) => r['salesperson'])
                              .toSet()
                              .join(', ')),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Container(
          key: _locationKey,
          decoration: _reviews.location.isEmpty ? null : BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: AppTheme.danger, width: 2),
            boxShadow: [BoxShadow(color: AppTheme.danger.withOpacity(0.15), blurRadius: 10)],
          ),
          child: _card(
          title: _reviews.location.isEmpty ? 'Location' : 'Location — review needed',
          icon: _reviews.location.isEmpty ? Icons.location_on_outlined : Icons.location_searching,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
           (lat != null && lng != null)
              ? Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${lat.toStringAsFixed(5)}, ${lng.toStringAsFixed(5)}',
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                    TextButton.icon(
                      icon: const Icon(Icons.copy, size: 15),
                      label: const Text('Copy'),
                      onPressed: () => _copy(
                          '${lat.toStringAsFixed(6)}, ${lng.toStringAsFixed(6)}',
                          'Coordinates'),
                    ),
                    TextButton.icon(
                      icon: const Icon(Icons.map_outlined, size: 15),
                      label: const Text('Open in Maps'),
                      onPressed: () => _openMaps(lat, lng),
                    ),
                    _locHistoryButton(lat, lng),
                  ],
                )
              : Row(children: [
                  const Expanded(child: Text('No location set for this shop.',
                      style: TextStyle(fontSize: 13, color: AppTheme.textSecondary))),
                  _locHistoryButton(null, null),
                ]),
            if (_sameLoc.isNotEmpty)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(top: 8),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.deepOrange.withOpacity(0.06),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.deepOrange.withOpacity(0.35)),
                ),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Icon(Icons.wrong_location_outlined, size: 16, color: Colors.deepOrange),
                  const SizedBox(width: 8),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('Same location as ${_sameLoc.length == 1 ? 'another customer' : '${_sameLoc.length} other customers'}',
                        style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Colors.deepOrange)),
                    for (final o in _sameLoc)
                      Text('${'${o['code'] ?? ''}  ${o['shop_name'] ?? ''}'.trim()}'
                          '${'${o['address'] ?? ''}'.isNotEmpty ? ' — ${o['address']}' : ''}',
                          style: const TextStyle(fontSize: 12)),
                    const Text('Check that this is not the same shop entered twice or a location copied from another customer.',
                        style: TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
                  ])),
                ]),
              ),
            PendingLocationReview(data: _reviews, onDone: _afterReview),
            CustomerOtherLocations(
                customerId: _customerId, shopName: _shopName, shopCode: c['code'] as String?),
          ]),
        ),
        ),
        // Notes for the salesperson's shop brief — only while Smart route guide is ON.
        ShopNotesPanel(orgId: ref.read(currentUserProvider)?.orgId ?? '', customerId: _customerId),
      ],
    );
  }

  Widget _targetCard() {
    final pct = _target > 0 ? (_achieved / _target).clamp(0.0, 1.0) : 0.0;
    final pctLabel = _target > 0 ? (_achieved / _target * 100).round() : 0;
    final met = _target > 0 && _achieved >= _target - 0.005;
    final barColor = met
        ? AppTheme.success
        : (pct >= 0.5 ? AppTheme.primary : Colors.orange);
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppTheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.flag_outlined,
                  size: 18, color: AppTheme.textSecondary),
              const SizedBox(width: 8),
              const Flexible(
                child: Text('Sales target — this month',
                    overflow: TextOverflow.ellipsis,
                    style:
                        TextStyle(fontSize: 13, color: AppTheme.textSecondary)),
              ),
              const Spacer(),
              if (_loadingTarget)
                const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2))
              else if (_target > 0)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                      color: barColor.withOpacity(0.12),
                      borderRadius: BorderRadius.circular(6)),
                  child: Text('$pctLabel%',
                      style: TextStyle(
                          color: barColor,
                          fontSize: 12,
                          fontWeight: FontWeight.w700)),
                ),
            ],
          ),
          const SizedBox(height: 10),
          if (_target <= 0)
            const Text('No target set for this customer.',
                style: TextStyle(fontSize: 13, color: AppTheme.textSecondary))
          else ...[
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.end,
              spacing: 6,
              children: [
                Text('Rs ${_money.format(_achieved)}',
                    style: TextStyle(
                        fontSize: 26,
                        fontWeight: FontWeight.w800,
                        color: barColor)),
                Text('/ Rs ${_money.format(_target)}',
                    style: const TextStyle(
                        fontSize: 14, color: AppTheme.textSecondary)),
              ],
            ),
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: pct,
                minHeight: 10,
                backgroundColor: AppTheme.border.withOpacity(0.4),
                valueColor: AlwaysStoppedAnimation<Color>(barColor),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              met
                  ? 'Target met'
                  : 'Rs ${_money.format(_target - _achieved)} to go',
              style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: met ? AppTheme.success : AppTheme.textSecondary),
            ),
          ],
        ],
      ),
    );
  }

  Widget _creditCard(double? creditLimit) {
    final owed = _arTotal; // positive = receivable, negative = credit balance
    final isCredit = owed < -0.005;
    final overLimit =
        creditLimit != null && creditLimit > 0 && owed > creditLimit + 0.005;

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
            color: overLimit ? AppTheme.danger : AppTheme.border,
            width: overLimit ? 1.4 : 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.account_balance_wallet_outlined,
                  size: 18, color: AppTheme.textSecondary),
              const SizedBox(width: 8),
              const Text('Outstanding',
                  style:
                      TextStyle(fontSize: 13, color: AppTheme.textSecondary)),
              const Spacer(),
              if (_loadingAr)
                const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2)),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            isCredit
                ? 'Rs ${_money2.format(owed.abs())} CR'
                : 'Rs ${_money2.format(owed)}',
            style: TextStyle(
              fontSize: 30,
              fontWeight: FontWeight.w800,
              color: isCredit
                  ? AppTheme.success
                  : (overLimit ? AppTheme.danger : AppTheme.primary),
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 24,
            runSpacing: 10,
            children: [
              _miniStat(
                  'Credit limit',
                  creditLimit == null || creditLimit == 0
                      ? 'No limit'
                      : 'Rs ${_money.format(creditLimit)}'),
              if (creditLimit != null && creditLimit > 0)
                _miniStat(
                  'Available',
                  'Rs ${_money.format(creditLimit - owed)}',
                  color: overLimit ? AppTheme.danger : AppTheme.success,
                ),
              _miniStat('Open items', '${_openItems.length}'),
            ],
          ),
          if (overLimit) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: AppTheme.danger.withOpacity(0.10),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.warning_amber_rounded,
                      size: 15, color: AppTheme.danger),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      'Over credit limit by Rs ${_money.format(owed - creditLimit)}',
                      style: const TextStyle(
                          fontSize: 12,
                          color: AppTheme.danger,
                          fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (!_loadingAr && !isCredit && creditLimit != null && creditLimit > 0) ...[
            const SizedBox(height: 14),
            _creditUtilizationBar(creditLimit),
          ],
        ],
      ),
    );
  }

  /// Credit-limit utilization: how much of the customer's credit limit the
  /// current outstanding consumes. Green < 75%, amber 75–90%, deep-orange
  /// 90–100%, red over limit (bar caps full). Only shown when a positive
  /// limit is set and the customer isn't in a credit balance.
  Widget _creditUtilizationBar(double creditLimit) {
    final owed = _arTotal;
    final ratio = owed / creditLimit;
    final filled = (ratio.clamp(0.0, 1.0)).toDouble();
    final over = ratio > 1.0 + 1e-6;
    final color = over
        ? AppTheme.danger
        : (ratio >= 0.9
            ? Colors.deepOrange
            : (ratio >= 0.75 ? AppTheme.warning : AppTheme.success));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text('Credit used',
                style:
                    TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
            const Spacer(),
            Text('${(ratio * 100).round()}%',
                style: TextStyle(
                    fontSize: 12, fontWeight: FontWeight.w700, color: color)),
          ],
        ),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: LinearProgressIndicator(
            value: filled,
            minHeight: 8,
            backgroundColor: AppTheme.border,
            valueColor: AlwaysStoppedAnimation<Color>(color),
          ),
        ),
      ],
    );
  }

  // -------------------------------------------------------------- Receivables

  Widget _receivablesTab() {
    if (_loadingAr) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_arError != null) {
      return Center(
        child: Padding(
          padding: EdgeInsets.all(MediaQuery.of(context).size.width < 700 ? 16 : 32),
          child: Text('Failed to load receivables: $_arError',
              style: const TextStyle(color: AppTheme.danger)),
        ),
      );
    }
    return ListView(
      padding: EdgeInsets.fromLTRB(_pad, 20, _pad, 32),
      children: [
        Align(
          alignment: Alignment.centerRight,
          child: ElevatedButton.icon(
            icon: const Icon(Icons.payments_outlined, size: 18),
            label: const Text('Record payment'),
            onPressed: _recordPayment,
          ),
        ),
        const SizedBox(height: 12),
        LayoutBuilder(builder: (context, cs) {
          final cards = <Widget>[
            _bucketCard('Current (0-30)', _current, AppTheme.success),
            _bucketCard('31-60', _b1, AppTheme.warning),
            _bucketCard('61-90', _b2, Colors.orange),
            _bucketCard('91-120', _b3, Colors.deepOrange),
            _bucketCard('120+', _b4, AppTheme.danger),
            _bucketCard('Total', _arTotal, AppTheme.primary, bold: true),
          ];
          if (cs.maxWidth >= 640) {
            return Row(children: [
              for (var i = 0; i < cards.length; i++) ...[
                if (i > 0) const SizedBox(width: 10),
                Expanded(child: cards[i]),
              ],
            ]);
          }
          // Phone: two cards per row.
          final w = (cs.maxWidth - 10) / 2;
          return Wrap(spacing: 10, runSpacing: 10, children: [
            for (final c in cards) SizedBox(width: w, child: c),
          ]);
        }),
        const SizedBox(height: 20),
        const Text('Open items',
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
        const SizedBox(height: 10),
        _openItemsTable(),
      ],
    );
  }

  Widget _openItemsTable() {
    if (_openItems.isEmpty) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(28),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppTheme.border),
        ),
        child: const Center(
          child: Text('No open items — nothing outstanding.',
              style: TextStyle(color: AppTheme.textSecondary)),
        ),
      );
    }
    if (_narrow) {
      // Phone: one compact card per open item instead of a 5-column table.
      final df = DateFormat('d MMM yyyy');
      return Column(children: [
        for (final inv in _openItems)
          Builder(builder: (_) {
            final age = inv['ageDays'] as int;
            final (label, color) = _bucketOf(age);
            return Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: AppTheme.border),
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Expanded(
                    child: Text('${inv['voucher_number']}',
                        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
                  ),
                  Text(_money2.format(inv['outstanding'] as double),
                      style: const TextStyle(
                          fontSize: 13, fontWeight: FontWeight.w800, color: AppTheme.primary)),
                ]),
                const SizedBox(height: 4),
                Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  Text(df.format(inv['voucher_date'] as DateTime),
                      style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                  Text('$age days',
                      style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                        color: color.withOpacity(0.15), borderRadius: BorderRadius.circular(10)),
                    child: Text(label,
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: color)),
                  ),
                ]),
              ]),
            );
          }),
      ]);
    }
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppTheme.border),
      ),
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            color: AppTheme.background,
            child: Row(children: const [
              Expanded(
                  flex: 3,
                  child: Text('Voucher #',
                      style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: AppTheme.textSecondary))),
              Expanded(
                  flex: 3,
                  child: Text('Date',
                      style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: AppTheme.textSecondary))),
              Expanded(
                  flex: 2,
                  child: Align(
                      alignment: Alignment.centerRight,
                      child: Text('Days',
                          style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: AppTheme.textSecondary)))),
              Expanded(
                  flex: 3,
                  child: Align(
                      alignment: Alignment.center,
                      child: Text('Bucket',
                          style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: AppTheme.textSecondary)))),
              Expanded(
                  flex: 3,
                  child: Align(
                      alignment: Alignment.centerRight,
                      child: Text('Outstanding',
                          style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: AppTheme.textSecondary)))),
            ]),
          ),
          const Divider(height: 1),
          ListView.separated(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: _openItems.length,
            separatorBuilder: (_, __) => const Divider(height: 1),
            itemBuilder: (_, i) {
              final inv = _openItems[i];
              final age = inv['ageDays'] as int;
              final (label, color) = _bucketOf(age);
              final df = DateFormat('d MMM yyyy');
              return Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
                child: Row(children: [
                  Expanded(
                      flex: 3,
                      child: Text(inv['voucher_number'] as String,
                          style: const TextStyle(
                              fontSize: 12, fontWeight: FontWeight.w600))),
                  Expanded(
                      flex: 3,
                      child: Text(df.format(inv['voucher_date'] as DateTime),
                          style: const TextStyle(
                              fontSize: 12, color: AppTheme.textSecondary))),
                  Expanded(
                      flex: 2,
                      child: Align(
                          alignment: Alignment.centerRight,
                          child: Text('$age',
                              style: const TextStyle(fontSize: 12)))),
                  Expanded(
                      flex: 3,
                      child: Align(
                          alignment: Alignment.center,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 2),
                            decoration: BoxDecoration(
                                color: color.withOpacity(0.15),
                                borderRadius: BorderRadius.circular(10)),
                            child: Text(label,
                                style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: color)),
                          ))),
                  Expanded(
                      flex: 3,
                      child: Align(
                          alignment: Alignment.centerRight,
                          child: Text(
                              _money2.format(inv['outstanding'] as double),
                              style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: AppTheme.primary)))),
                ]),
              );
            },
          ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------- Visits

  Widget _visitsTab() {
    return Column(
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(_pad, 16, _pad, 8),
          child: Row(
            children: [
              Text('${_visits.length} recent visit${_visits.length == 1 ? "" : "s"}',
                  style: const TextStyle(
                      fontSize: 13, color: AppTheme.textSecondary)),
              const Spacer(),
              OutlinedButton.icon(
                icon: const Icon(Icons.history, size: 16),
                label: const Text('Full visit history'),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => CustomerHistoryScreen(
                      customerId: _customerId,
                      customerName: _shopName,
                      customerCode: _code,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: _loadingVisits
              ? const Center(child: CircularProgressIndicator())
              : _visits.isEmpty
                  ? const Center(
                      child: Text('No visits recorded yet',
                          style: TextStyle(color: AppTheme.textSecondary)))
                  : ListView.separated(
                      padding: EdgeInsets.fromLTRB(_pad, 8, _pad, 32),
                      itemCount: _visits.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 10),
                      itemBuilder: (_, i) => _visitCard(_visits[i]),
                    ),
        ),
      ],
    );
  }

  Widget _visitCard(Map<String, dynamic> v) {
    final status = v['status'] as String? ?? '';
    final ts = v['timestamp'] != null
        ? DateTime.tryParse(v['timestamp'] as String)?.toLocal()
        : null;
    final salesperson = v['user_name'] as String? ?? '—';
    final role = v['user_role'] as String? ?? '';
    final amount = (v['amount'] as int?) ?? 0;
    final receipt = v['receipt_number'] as String?;
    final notes = v['notes'] as String?;
    final (icon, color, label0) = _statusOf(status);
    // Verified at another of this customer's locations (e.g. Godown).
    final place = '${v['location_name'] ?? ''}'.trim();
    final label = status == 'verified' && place.isNotEmpty ? '$label0 · $place' : label0;

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppTheme.border),
      ),
      padding: const EdgeInsets.all(14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: color, size: 18),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: color.withOpacity(0.12),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(label,
                        style: TextStyle(
                            fontSize: 10,
                            color: color,
                            fontWeight: FontWeight.w700)),
                  ),
                  if (ts != null)
                    Text(DateFormat(orgTime('d MMM y · HH:mm')).format(ts),
                        style: const TextStyle(
                            fontSize: 12, color: AppTheme.textSecondary)),
                ]),
                const SizedBox(height: 6),
                Text(role.isEmpty ? salesperson : '$salesperson · $role',
                    style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: AppTheme.textSecondary)),
                if (notes != null && notes.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(notes,
                      style: const TextStyle(
                          fontSize: 11,
                          fontStyle: FontStyle.italic,
                          color: AppTheme.textSecondary)),
                ],
              ],
            ),
          ),
          if (amount > 0) ...[
            const SizedBox(width: 12),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text('Rs $amount',
                    style: const TextStyle(
                        fontSize: 14, fontWeight: FontWeight.w800)),
                if (receipt != null && receipt.isNotEmpty)
                  Text('#$receipt',
                      style: const TextStyle(
                          fontSize: 11, color: AppTheme.textSecondary)),
              ],
            ),
          ],
        ],
      ),
    );
  }

  // -------------------------------------------------------------- Intel

  Widget _intelTab() {
    if (_loadingIntel) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_placement.isEmpty && _competitors.isEmpty) {
      return const Center(
        child: Text('No survey intel recorded for this shop yet',
            style: TextStyle(color: AppTheme.textSecondary)),
      );
    }
    return ListView(
      padding: EdgeInsets.fromLTRB(_pad, 20, _pad, 32),
      children: [
        _card(
          title: 'Our product placement',
          icon: Icons.inventory_2_outlined,
          child: _placement.isEmpty
              ? const Text('No placement audits yet.',
                  style:
                      TextStyle(fontSize: 13, color: AppTheme.textSecondary))
              : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  _placementTrendSection(),
                  for (final p in _placement) _placementRow(p),
                ]),
        ),
        const SizedBox(height: 16),
        _card(
          title: 'Competitor presence',
          icon: Icons.groups_2_outlined,
          child: _competitors.isEmpty
              ? const Text('No competitor spottings yet.',
                  style:
                      TextStyle(fontSize: 13, color: AppTheme.textSecondary))
              : Column(
                  children: [for (final c in _competitors) _competitorRow(c)]),
        ),
      ],
    );
  }

  // ── Placement trend for THIS shop: coverage line + SKU timeline grid ────
  //
  // Audits accumulate (nothing is overwritten), so per audit DATE we can
  // snapshot "latest status per SKU up to that date" for the coverage line,
  // and show each SKU's raw check on each date in the grid.

  Widget _placementTrendSection() {
    // Distinct audit dates (local), ascending; grid shows the last 10.
    final dateSet = <String>{};
    for (final h in _paHistory) {
      final d = DateTime.tryParse('${h['at']}')?.toLocal();
      if (d != null) dateSet.add(DateFormat('yyyy-MM-dd').format(d));
    }
    final allDates = dateSet.toList()..sort();
    if (allDates.length < 2) return const SizedBox.shrink();
    final gridDates = allDates.length > 10
        ? allDates.sublist(allDates.length - 10)
        : allDates;

    // Ascending sweep: per-date last status per SKU + snapshot coverage.
    final asc = List<Map<String, dynamic>>.from(_paHistory)
      ..sort((a, b) => '${a['at']}'.compareTo('${b['at']}'));
    final latest = <String, bool>{}; // pid -> present (as of sweep position)
    final byDate = <String, Map<String, bool>>{}; // date -> pid -> present
    final coverage = <MapEntry<String, double>>[]; // date -> %
    var idx = 0;
    for (final date in allDates) {
      while (idx < asc.length) {
        final d = DateTime.tryParse('${asc[idx]['at']}')?.toLocal();
        if (d == null) { idx++; continue; }
        final ds = DateFormat('yyyy-MM-dd').format(d);
        if (ds.compareTo(date) > 0) break;
        final pid = asc[idx]['pid'] as String;
        final pres = asc[idx]['present'] == true;
        latest[pid] = pres;
        (byDate[ds] ??= {})[pid] = pres;
        idx++;
      }
      if (latest.isNotEmpty) {
        final present = latest.values.where((v) => v).length;
        coverage.add(MapEntry(date, present / latest.length * 100));
      }
    }

    String dLabel(String ymd) {
      final d = DateTime.parse(ymd);
      return '${d.day}/${d.month}';
    }

    // Product rows in the same order as the list below (latest first).
    final prods = [
      for (final p in _placement)
        {
          'pid': p['product_id'] as String,
          'name': p['name'] as String? ?? '—',
        }
    ];

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      // ── Coverage line ──
      Row(children: [
        const Icon(Icons.trending_up, size: 15, color: AppTheme.primary),
        const SizedBox(width: 6),
        const Text('Shelf coverage over time',
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700)),
        const Spacer(),
        Text('${coverage.length} audit days',
            style: const TextStyle(
                fontSize: 11, color: AppTheme.textSecondary)),
      ]),
      const SizedBox(height: 8),
      SizedBox(
        height: 130,
        child: LineChart(LineChartData(
          minY: 0,
          maxY: 100,
          minX: 0,
          maxX: (coverage.length - 1).toDouble(),
          gridData: const FlGridData(show: true, drawVerticalLine: false),
          titlesData: FlTitlesData(
            rightTitles:
                const AxisTitles(sideTitles: SideTitles(showTitles: false)),
            topTitles:
                const AxisTitles(sideTitles: SideTitles(showTitles: false)),
            leftTitles: const AxisTitles(
                sideTitles: SideTitles(
                    showTitles: true, reservedSize: 30, interval: 50)),
            bottomTitles: AxisTitles(
              sideTitles: SideTitles(
                showTitles: true,
                reservedSize: 20,
                interval: (coverage.length / 6).ceilToDouble().clamp(1, 99),
                getTitlesWidget: (v, _) {
                  final i = v.toInt();
                  if (i < 0 || i >= coverage.length) {
                    return const SizedBox.shrink();
                  }
                  return Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text(dLabel(coverage[i].key),
                        style: const TextStyle(
                            fontSize: 9.5, color: AppTheme.textSecondary)),
                  );
                },
              ),
            ),
          ),
          borderData: FlBorderData(show: false),
          lineTouchData: LineTouchData(
            touchTooltipData: LineTouchTooltipData(
              getTooltipItems: (spots) => [
                for (final s in spots)
                  LineTooltipItem('${s.y.toStringAsFixed(0)}%',
                      const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: Colors.white)),
              ],
            ),
          ),
          lineBarsData: [
            LineChartBarData(
              spots: [
                for (var i = 0; i < coverage.length; i++)
                  FlSpot(i.toDouble(), coverage[i].value),
              ],
              color: AppTheme.primary,
              barWidth: 2.5,
              isCurved: false,
              dotData: const FlDotData(show: true),
              belowBarData: BarAreaData(
                  show: true, color: AppTheme.primary.withOpacity(0.08)),
            ),
          ],
        )),
      ),
      const SizedBox(height: 14),
      // ── SKU timeline grid ──
      const Text('SKU history',
          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700)),
      const SizedBox(height: 6),
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const SizedBox(width: 190),
            for (final d in gridDates)
              SizedBox(
                  width: 52,
                  child: Text(dLabel(d),
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: AppTheme.textSecondary))),
          ]),
          const SizedBox(height: 4),
          for (final pr in prods)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(children: [
                SizedBox(
                    width: 190,
                    child: Text(pr['name'] as String,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11.5))),
                for (final d in gridDates)
                  SizedBox(
                    width: 52,
                    child: Center(child: () {
                      final v = byDate[d]?[pr['pid']];
                      if (v == null) {
                        return const Text('—',
                            style: TextStyle(
                                fontSize: 11,
                                color: AppTheme.textSecondary));
                      }
                      return Icon(v ? Icons.check_circle : Icons.cancel,
                          size: 15,
                          color: v ? AppTheme.success : AppTheme.danger);
                    }()),
                  ),
              ]),
            ),
        ]),
      ),
      const SizedBox(height: 14),
      const Divider(height: 1),
      const SizedBox(height: 8),
      const Text('LATEST STATUS',
          style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: AppTheme.textSecondary,
              letterSpacing: 0.5)),
      const SizedBox(height: 2),
    ]);
  }

  Widget _placementRow(Map<String, dynamic> p) {
    final present = p['present'] as bool? ?? false;
    final sku = p['sku'] as String?;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        children: [
          Icon(present ? Icons.check_circle : Icons.cancel,
              size: 16, color: present ? AppTheme.success : AppTheme.danger),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(p['name'] as String? ?? '—',
                    style: const TextStyle(
                        fontSize: 13, fontWeight: FontWeight.w600)),
                if (sku != null && sku.isNotEmpty)
                  Text(sku,
                      style: const TextStyle(
                          fontSize: 11, color: AppTheme.textSecondary)),
                if (p['source'] == 'invoice')
                  Text('From invoice ${p['ref'] ?? ''} (Auto Pilot)',
                      style: const TextStyle(fontSize: 11, color: AppTheme.primary)),
              ],
            ),
          ),
          Text(present ? 'Present' : 'Absent',
              style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: present ? AppTheme.success : AppTheme.danger)),
          const SizedBox(width: 10),
          Text(_intelDate(p['surveyed_at'] as String?),
              style: const TextStyle(
                  fontSize: 11, color: AppTheme.textSecondary)),
        ],
      ),
    );
  }

  Widget _competitorRow(Map<String, dynamic> c) {
    final price = c['price'];
    final specs = c['specs'] as String?;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Expanded(
              child: Text(c['category'] as String? ?? '—',
                  style: const TextStyle(
                      fontSize: 12, color: AppTheme.textSecondary)),
            ),
            Text(_intelDate(c['surveyed_at'] as String?),
                style: const TextStyle(
                    fontSize: 11, color: AppTheme.textSecondary)),
          ]),
          const SizedBox(height: 2),
          Row(children: [
            Expanded(
              child: Text(c['brand'] as String? ?? '—',
                  style: const TextStyle(
                      fontSize: 13, fontWeight: FontWeight.w700)),
            ),
            if (price != null)
              Text('PKR $price',
                  style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: AppTheme.primary)),
          ]),
          if (specs != null && specs.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(specs,
                style: const TextStyle(
                    fontSize: 11,
                    fontStyle: FontStyle.italic,
                    color: AppTheme.textSecondary)),
          ],
        ],
      ),
    );
  }

  String _intelDate(String? iso) {
    if (iso == null) return '—';
    final dt = DateTime.tryParse(iso)?.toLocal();
    if (dt == null) return '—';
    return DateFormat('d MMM y').format(dt);
  }

  // -------------------------------------------------------------- Activities

  Future<void> _loadActivities() async {
    setState(() => _loadingActs = true);
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) {
      setState(() => _loadingActs = false);
      return;
    }
    try {
      final client = Supabase.instance.client;
      final users = await client
          .from('users')
          .select('id, name, role')
          .eq('org_id', orgId).or('role.is.null,role.neq.retailer')
          .order('name');
      final names = <String, String>{};
      for (final u in users) {
        names[u['id'] as String] = (u['name'] as String?) ?? 'Unknown';
      }
      final rows = await client
          .from('customer_activities')
          .select()
          .eq('customer_id', _customerId)
          .order('created_at', ascending: false);
      if (!mounted) return;
      setState(() {
        _orgUsers = List<Map<String, dynamic>>.from(users);
        _userNames = names;
        _activities = List<Map<String, dynamic>>.from(rows);
        _loadingActs = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _activities = [];
        _loadingActs = false;
      });
    }
  }

  Future<void> _toggleActivityDone(Map<String, dynamic> a) async {
    final done = (a['status'] as String?) == 'done';
    try {
      await Supabase.instance.client.from('customer_activities').update({
        'status': done ? 'open' : 'done',
        'completed_at': done ? null : DateTime.now().toUtc().toIso8601String(),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', a['id']);
      _loadActivities();
    } catch (_) {/* ignore */}
  }

  Future<void> _deleteActivity(String id) async {
    try {
      await Supabase.instance.client
          .from('customer_activities')
          .delete()
          .eq('id', id);
      _loadActivities();
    } catch (_) {/* ignore */}
  }

  Future<void> _editFollowUp(Map<String, dynamic> a) async {
    String type = (a['type'] as String?) ?? 'call';
    const types = ['note', 'call', 'visit', 'collection', 'other'];
    if (!types.contains(type)) type = 'other';
    final noteCtrl = TextEditingController(text: a['note'] as String? ?? '');
    DateTime? due = DateTime.tryParse('${a['due_date']}');
    String? assignee = a['assigned_to'] as String?;

    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('Edit follow-up'),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  DropdownButtonFormField<String>(
                    value: type,
                    decoration: const InputDecoration(labelText: 'Type'),
                    items: const [
                      DropdownMenuItem(value: 'note', child: Text('Note')),
                      DropdownMenuItem(value: 'call', child: Text('Call')),
                      DropdownMenuItem(value: 'visit', child: Text('Visit')),
                      DropdownMenuItem(
                          value: 'collection', child: Text('Collection')),
                      DropdownMenuItem(value: 'other', child: Text('Other')),
                    ],
                    onChanged: (v) => setS(() => type = v ?? type),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: noteCtrl,
                    maxLines: 3,
                    decoration: const InputDecoration(
                        labelText: 'What needs doing?',
                        alignLabelWithHint: true),
                  ),
                  const SizedBox(height: 12),
                  InkWell(
                    onTap: () async {
                      final picked = await showDatePicker(
                        context: ctx,
                        initialDate: due ?? DateTime.now(),
                        firstDate:
                            DateTime.now().subtract(const Duration(days: 365)),
                        lastDate: DateTime.now().add(const Duration(days: 365)),
                      );
                      if (picked != null) setS(() => due = picked);
                    },
                    child: InputDecorator(
                      decoration: const InputDecoration(labelText: 'Due date'),
                      child: Text(due == null
                          ? 'Pick a date'
                          : DateFormat('d MMM y').format(due!)),
                    ),
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String?>(
                    value: assignee,
                    decoration: const InputDecoration(labelText: 'Assign to'),
                    items: [
                      const DropdownMenuItem<String?>(
                          value: null, child: Text('Unassigned')),
                      for (final u in _orgUsers)
                        DropdownMenuItem<String?>(
                          value: u['id'] as String,
                          child: Text(
                            (u['role'] != null &&
                                    (u['role'] as String).isNotEmpty)
                                ? '${u['name'] ?? 'Unknown'}  ·  ${u['role']}'
                                : '${u['name'] ?? 'Unknown'}',
                          ),
                        ),
                    ],
                    onChanged: (v) => setS(() => assignee = v),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () async {
                if (noteCtrl.text.trim().isEmpty) {
                  ScaffoldMessenger.of(ctx).showSnackBar(
                      const SnackBar(content: Text('Add a note first')));
                  return;
                }
                try {
                  await Supabase.instance.client
                      .from('customer_activities')
                      .update({
                    'type': type,
                    'note': noteCtrl.text.trim(),
                    'due_date': due != null
                        ? DateFormat('yyyy-MM-dd').format(due!)
                        : null,
                    'assigned_to': assignee,
                    'updated_at': DateTime.now().toUtc().toIso8601String(),
                  }).eq('id', a['id']);
                  if (ctx.mounted) {
                    Navigator.of(ctx, rootNavigator: true).pop();
                  }
                  _loadActivities();
                } catch (e) {
                  if (ctx.mounted) {
                    ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(
                        content: Text(
                            'Failed: ${e.toString().split('\n').first}')));
                  }
                }
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _activityDialog(bool isFollowup) async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    String type = isFollowup ? 'call' : 'note';
    final noteCtrl = TextEditingController();
    DateTime? due =
        isFollowup ? DateTime.now().add(const Duration(days: 1)) : null;
    String? assignee;

    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(isFollowup ? 'Add follow-up' : 'Log activity'),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  DropdownButtonFormField<String>(
                    value: type,
                    decoration: const InputDecoration(labelText: 'Type'),
                    items: const [
                      DropdownMenuItem(value: 'note', child: Text('Note')),
                      DropdownMenuItem(value: 'call', child: Text('Call')),
                      DropdownMenuItem(value: 'visit', child: Text('Visit')),
                      DropdownMenuItem(
                          value: 'collection', child: Text('Collection')),
                      DropdownMenuItem(value: 'other', child: Text('Other')),
                    ],
                    onChanged: (v) => setS(() => type = v ?? type),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: noteCtrl,
                    maxLines: 3,
                    decoration: InputDecoration(
                      labelText: isFollowup ? 'What needs doing?' : 'Note',
                      alignLabelWithHint: true,
                    ),
                  ),
                  const SizedBox(height: 12),
                  if (isFollowup) ...[
                    InkWell(
                      onTap: () async {
                        final picked = await showDatePicker(
                          context: ctx,
                          initialDate: due ?? DateTime.now(),
                          firstDate:
                              DateTime.now().subtract(const Duration(days: 1)),
                          lastDate:
                              DateTime.now().add(const Duration(days: 365)),
                        );
                        if (picked != null) setS(() => due = picked);
                      },
                      child: InputDecorator(
                        decoration:
                            const InputDecoration(labelText: 'Due date'),
                        child: Text(
                          due == null
                              ? 'Pick a date'
                              : DateFormat('d MMM y').format(due!),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],
                  DropdownButtonFormField<String?>(
                    value: assignee,
                    decoration: const InputDecoration(labelText: 'Assign to'),
                    items: [
                      const DropdownMenuItem<String?>(
                          value: null, child: Text('Unassigned')),
                      for (final u in _orgUsers)
                        DropdownMenuItem<String?>(
                          value: u['id'] as String,
                          child: Text(
                            (u['role'] != null &&
                                    (u['role'] as String).isNotEmpty)
                                ? '${u['name'] ?? 'Unknown'}  ·  ${u['role']}'
                                : '${u['name'] ?? 'Unknown'}',
                          ),
                        ),
                    ],
                    onChanged: (v) => setS(() => assignee = v),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () =>
                  Navigator.of(ctx, rootNavigator: true).pop(),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () async {
                if (noteCtrl.text.trim().isEmpty) {
                  ScaffoldMessenger.of(ctx).showSnackBar(
                      const SnackBar(content: Text('Add a note first')));
                  return;
                }
                try {
                  await Supabase.instance.client
                      .from('customer_activities')
                      .insert({
                    'id': 'act_${DateTime.now().millisecondsSinceEpoch}',
                    'org_id': orgId,
                    'customer_id': _customerId,
                    'type': type,
                    'note': noteCtrl.text.trim(),
                    'due_date': (isFollowup && due != null)
                        ? DateFormat('yyyy-MM-dd').format(due!)
                        : null,
                    'assigned_to': assignee,
                    'status': 'open',
                    'created_by':
                        Supabase.instance.client.auth.currentUser?.id,
                  });
                  if (ctx.mounted) {
                    Navigator.of(ctx, rootNavigator: true).pop();
                  }
                  _loadActivities();
                } catch (e) {
                  if (ctx.mounted) {
                    ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(
                        content: Text(
                            'Failed: ${e.toString().split('\n').first}')));
                  }
                }
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _activitiesTab() {
    if (_loadingActs) {
      return const Center(child: CircularProgressIndicator());
    }
    final open = _activities
        .where((a) =>
            a['due_date'] != null && (a['status'] as String?) == 'open')
        .toList()
      ..sort((a, b) =>
          (a['due_date'] as String).compareTo(b['due_date'] as String));
    final log = _activities
        .where((a) =>
            !(a['due_date'] != null && (a['status'] as String?) == 'open'))
        .toList();

    return Column(
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(_pad, 16, _pad, 8),
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              const Text('Activities & follow-ups',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
              Row(mainAxisSize: MainAxisSize.min, children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.note_add_outlined, size: 16),
                  label: const Text('Log activity'),
                  onPressed: () => _activityDialog(false),
                ),
                const SizedBox(width: 8),
                ElevatedButton.icon(
                  icon: const Icon(Icons.add_task, size: 16),
                  label: const Text('Add follow-up'),
                  onPressed: () => _activityDialog(true),
                ),
              ]),
            ],
          ),
        ),
        Expanded(
          child: (open.isEmpty && log.isEmpty)
              ? const Center(
                  child: Text(
                      'No activities yet — log a note or add a follow-up',
                      style: TextStyle(color: AppTheme.textSecondary)))
              : ListView(
                  padding: EdgeInsets.fromLTRB(_pad, 8, _pad, 32),
                  children: [
                    if (open.isNotEmpty) ...[
                      const Text('Open follow-ups',
                          style: TextStyle(
                              fontSize: 13, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 8),
                      for (final a in open) _followupCard(a),
                      const SizedBox(height: 20),
                    ],
                    if (log.isNotEmpty) ...[
                      const Text('Activity log',
                          style: TextStyle(
                              fontSize: 13, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 8),
                      for (final a in log) _activityCard(a),
                    ],
                  ],
                ),
        ),
      ],
    );
  }

  Widget _followupCard(Map<String, dynamic> a) {
    final due = DateTime.tryParse('${a['due_date']}');
    final now = DateTime.now();
    final overdue =
        due != null && due.isBefore(DateTime(now.year, now.month, now.day));
    final assignee = a['assigned_to'] as String?;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
            color: overdue
                ? AppTheme.danger.withOpacity(0.5)
                : AppTheme.border),
      ),
      padding: const EdgeInsets.all(12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            onTap: () => _toggleActivityDone(a),
            child: const Icon(Icons.radio_button_unchecked,
                size: 20, color: AppTheme.textSecondary),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  _typeChip(a['type'] as String?),
                  if (due != null)
                    Text(DateFormat('d MMM y').format(due),
                        style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: overdue
                                ? AppTheme.danger
                                : AppTheme.textSecondary)),
                  if (overdue)
                    const Padding(
                      padding: EdgeInsets.zero,
                      child: Text('overdue',
                          style: TextStyle(
                              fontSize: 11,
                              color: AppTheme.danger,
                              fontWeight: FontWeight.w700)),
                    ),
                ]),
                const SizedBox(height: 4),
                Text(a['note'] as String? ?? '',
                    style: const TextStyle(fontSize: 13)),
                const SizedBox(height: 6),
                Row(children: [
                  const Icon(Icons.person_outline,
                      size: 13, color: AppTheme.textSecondary),
                  const SizedBox(width: 4),
                  Text(
                      assignee == null
                          ? 'Unassigned'
                          : (_userNames[assignee] ?? 'Unknown'),
                      style: const TextStyle(
                          fontSize: 11, color: AppTheme.textSecondary)),
                ]),
              ],
            ),
          ),
          IconButton(
            icon: const Icon(Icons.edit_outlined,
                size: 16, color: AppTheme.textSecondary),
            onPressed: () => _editFollowUp(a),
            tooltip: 'Edit',
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline,
                size: 16, color: AppTheme.textSecondary),
            onPressed: () => _deleteActivity(a['id'] as String),
            tooltip: 'Delete',
          ),
        ],
      ),
    );
  }

  Widget _activityCard(Map<String, dynamic> a) {
    final isTask = a['due_date'] != null;
    final done = (a['status'] as String?) == 'done';
    final created = DateTime.tryParse('${a['created_at']}')?.toLocal();
    final assignee = a['assigned_to'] as String?;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppTheme.border),
      ),
      padding: const EdgeInsets.all(12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(done ? Icons.check_circle : Icons.notes,
              size: 18,
              color: done ? AppTheme.success : AppTheme.textSecondary),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  _typeChip(a['type'] as String?),
                  if (created != null)
                    Text(DateFormat(orgTime('d MMM y · HH:mm')).format(created),
                        style: const TextStyle(
                            fontSize: 11, color: AppTheme.textSecondary)),
                  if (isTask && done)
                    const Padding(
                      padding: EdgeInsets.zero,
                      child: Text('done',
                          style: TextStyle(
                              fontSize: 11,
                              color: AppTheme.success,
                              fontWeight: FontWeight.w700)),
                    ),
                ]),
                const SizedBox(height: 4),
                Text(a['note'] as String? ?? '',
                    style: const TextStyle(fontSize: 13)),
                if (assignee != null) ...[
                  const SizedBox(height: 6),
                  Row(children: [
                    const Icon(Icons.person_outline,
                        size: 13, color: AppTheme.textSecondary),
                    const SizedBox(width: 4),
                    Text(_userNames[assignee] ?? 'Unknown',
                        style: const TextStyle(
                            fontSize: 11, color: AppTheme.textSecondary)),
                  ]),
                ],
              ],
            ),
          ),
          if (isTask && done)
            IconButton(
              icon: const Icon(Icons.undo,
                  size: 16, color: AppTheme.textSecondary),
              onPressed: () => _toggleActivityDone(a),
              tooltip: 'Reopen',
            ),
        ],
      ),
    );
  }

  Widget _typeChip(String? type) {
    final t = (type == null || type.isEmpty) ? 'note' : type;
    final label = t[0].toUpperCase() + t.substring(1);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: AppTheme.primary.withOpacity(0.1),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(label,
          style: const TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w700,
              color: AppTheme.primary)),
    );
  }

  // -------------------------------------------------------------- shared bits

  (String, Color) _bucketOf(int age) {
    if (age <= 30) return ('0-30', AppTheme.success);
    if (age <= 60) return ('31-60', AppTheme.warning);
    if (age <= 90) return ('61-90', Colors.orange);
    if (age <= 120) return ('91-120', Colors.deepOrange);
    return ('120+', AppTheme.danger);
  }

  (IconData, Color, String) _statusOf(String status) {
    return switch (status) {
      'verified' => (Icons.check_circle, AppTheme.success, 'Verified'),
      'outside' => (Icons.warning_amber_rounded, AppTheme.warning, 'Outside'),
      'noLocation' => (
          Icons.location_off_outlined,
          AppTheme.danger,
          'No location'
        ),
      'skipped' => (Icons.skip_next, AppTheme.textSecondary, 'Skipped'),
      _ => (Icons.circle_outlined, AppTheme.textSecondary,
          status.isEmpty ? 'Visit' : status),
    };
  }

  Widget _card(
      {required String title, required IconData icon, required Widget child}) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppTheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Icon(icon, size: 18, color: AppTheme.textSecondary),
            const SizedBox(width: 8),
            Text(title,
                style:
                    const TextStyle(fontSize: 13, fontWeight: FontWeight.w800)),
          ]),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }

  Widget _infoRow(IconData icon, String label, String value,
      {VoidCallback? onTap}) {
    final content = Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 15, color: AppTheme.textSecondary),
          const SizedBox(width: 10),
          SizedBox(
            width: 90,
            child: Text(label,
                style: const TextStyle(
                    fontSize: 12, color: AppTheme.textSecondary)),
          ),
          Expanded(
            child: Text(value,
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: onTap != null ? AppTheme.primary : null)),
          ),
          if (onTap != null)
            const Icon(Icons.copy, size: 13, color: AppTheme.textSecondary),
        ],
      ),
    );
    return onTap == null
        ? content
        : InkWell(onTap: onTap, child: content);
  }

  Widget _miniStat(String label, String value, {Color? color}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label,
            style:
                const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
        const SizedBox(height: 2),
        Text(value,
            style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: color ?? Colors.black87)),
      ],
    );
  }

  Widget _bucketCard(String label, double v, Color c, {bool bold = false}) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppTheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label,
              style: const TextStyle(
                  fontSize: 11, color: AppTheme.textSecondary)),
          const SizedBox(height: 4),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(_money2.format(v),
                style: TextStyle(
                    fontSize: bold ? 16 : 14,
                    fontWeight: FontWeight.w800,
                    color: v.abs() > 0.005 ? c : AppTheme.textSecondary)),
          ),
        ],
      ),
    );
  }
}
