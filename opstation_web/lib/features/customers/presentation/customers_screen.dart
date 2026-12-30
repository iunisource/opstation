import 'package:opstation_web/core/utils/friendly_error.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'dart:convert';
import 'dart:html' as html;
import '../../../core/search/text_search.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/layout/main_layout.dart';
import '../../../core/permissions/access_control.dart';
import '../../auth/auth_controller.dart';
import '../../../core/widgets/responsive.dart';


import 'customer_history_screen.dart';
import '../../product_lines/product_line_rules.dart';
import '../../product_lines/product_line_widgets.dart';
import '../../product_lines/product_lines_repo.dart';
import 'erp_customer_360_screen.dart';
import 'customer_edit_review.dart';
import 'customer_other_locations.dart';
import '../../erp/widgets/duplicate_ref_guard.dart';

class CustomersScreen extends ConsumerStatefulWidget {
  final bool crmMode;
  const CustomersScreen({super.key, this.crmMode = false, this.focusId});
  final String? focusId;
  @override
  ConsumerState<CustomersScreen> createState() => _CustomersScreenState();
}

class _CustomersScreenState extends ConsumerState<CustomersScreen> {
  List<Map<String, dynamic>> _customers = [];
  List<Map<String, dynamic>> _filtered = [];
  List<String> _categories = [];
  List<String> _groups = [];
  bool _loading = true;
  bool _targetsEnabled = false; // org.customer_targets_enabled
  bool _customerSuperviseEnabled = false; // org.customer_supervise_flow
  // org.customer_deactivate_access ON → these users (besides admins) can
  // deactivate / activate customers (org.customer_deactivate_users).
  bool _deactivateAccessOn = false;
  Set<String> _deactivateUsers = {};
  // Customers with edits / field locations waiting for review (red dot on 360).
  Set<String> _reviewPendingIds = {};
  // Customers whose "Instant incentive" change is waiting for admin supervision (dot on 360, admins only).
  Set<String> _incPendingIds = {};
  // Customers whose location is the same as another active customer's (SQL 407):
  // id → names of the others.
  Map<String, String> _sharedLoc = {};
  final _searchCtrl = TextEditingController();
  String _missingFilter = 'all'; // all | contact | phone | either
  String _routeFilter = 'all'; // all | assigned | unassigned
  Set<String> _assignedCustomerIds = {}; // customers present in any route stop
  // More filters (behind the filter icon) — combine with the two dropdowns.
  List<Map<String, dynamic>> _routes = [];            // this org's routes (id, name)
  final Map<String, Set<String>> _routesByCustomer = {}; // customer_id -> route_ids
  String? _fRoute;     // specific route
  String? _fCategory;  // customer category
  String? _fGroup;     // customer group
  String _fStatus = 'all'; // all | active | inactive
  int get _moreFilterCount => [_fRoute, _fCategory, _fGroup].where((x) => x != null).length
      + (_fStatus != 'all' ? 1 : 0) + (_missingFilter != 'all' ? 1 : 0) + (_routeFilter != 'all' ? 1 : 0);

  // Labels for the "Show" (data-quality) filter, shared by the modal and chips.
  Map<String, String> get _missingLabels => {
    if (!widget.crmMode && _customerSuperviseEnabled) 'supervise_pending': 'Supervision pending',
    if (!widget.crmMode && (_reviewPendingIds.isNotEmpty || _missingFilter == 'review_pending'))
      'review_pending': 'Changes to review (${_reviewPendingIds.length})',
    if (!widget.crmMode && (_incPendingIds.isNotEmpty || _missingFilter == 'incentive_pending'))
      'incentive_pending': 'Incentive change to supervise (${_incPendingIds.length})',
    if (!widget.crmMode && (_sharedLoc.isNotEmpty || _missingFilter == 'shared_location'))
      'shared_location': 'Same location as another customer (${_sharedLoc.length})',
    'all': 'All customers',
    'contact': 'Missing: Contact Person',
    'phone': 'Missing: Phone',
    'either': 'Missing: Contact or Phone',
    'no_location': 'Missing: Location',
    'has_location': 'Has Location',
    'malformed': 'Malformed: Contact/Phone',
  };
  final Set<String> _selectedIds = {}; // for bulk delete (filtered rows)

  bool get _canBulk => !widget.crmMode && _canDeleteCustomer(ref.read(currentUserProvider)?.role);
  bool get _allFilteredSelected =>
      _filtered.isNotEmpty && _filtered.every((c) => _selectedIds.contains(c['id'] as String));

  @override
  void initState() {
    super.initState();
    _load().then((_) => _maybeFocus());
    _searchCtrl.addListener(_filter);
  }

  /// Open the focused customer's edit dialog when arriving from global search.
  void _maybeFocus() {
    final id = widget.focusId;
    if (id == null || !mounted) return;
    Map<String, dynamic>? row;
    for (final c in _customers) {
      if (c['id']?.toString() == id) { row = c; break; }
    }
    if (row != null) _showDialog(context, row);
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) return;
    try {
      final client = Supabase.instance.client;

      Future<T> safe<T>(Future<T> Function() f, T fallback) async {
        try { return await f(); } catch (_) { return fallback; }
      }

      // Everything that is not the customer list itself goes out at the same time as the
      // customers, and the slower extras (shared locations, pending reviews, routes) are
      // filled in after the list is already on screen.
      final cfgF = client.from('app_config').select('key, value, branch_id').eq('org_id', orgId).inFilter('key', [
        'org.categories', 'org.groups', 'org.customer_targets_enabled', 'org.customer_supervise_flow',
        'org.customer_deactivate_access', 'org.customer_deactivate_users',
      ]);
      final sharedF = safe<Map<String, String>>(() async {
        final out = <String, String>{};
        final sl = await client.rpc('customer_location_shared', params: {'p_org_id': orgId});
        for (final x in sl as List) { out['${x['customer_id']}'] = '${x['others'] ?? ''}'; }
        return out;
      }, {});
      final reviewF = safe<Set<String>>(() async {
        final rr = await client.from('customer_edit_reviews').select('customer_id')
            .eq('org_id', orgId).eq('status', 'pending').limit(5000);
        return {for (final x in rr as List) '${x['customer_id']}'};
      }, {});
      final me = ref.read(currentUserProvider)?.role;
      final incF = safe<Set<String>>(() async {
        if (!(me == WebUserRole.admin || me == WebUserRole.masterAdmin || me == WebUserRole.superAdmin)) return {};
        final ir = await client.from('customer_incentive_log').select('customer_id')
            .eq('org_id', orgId).filter('supervised_at', 'is', null).limit(5000);
        return {for (final x in ir as List) '${x['customer_id']}'};
      }, {});
      // Which customers are on a route? route_stops has no org_id, so scope by
      // this org's routes. Used by the "Route" filter (assigned/unassigned).
      final routesF = safe<(List<Map<String, dynamic>>, Set<String>, Map<String, Set<String>>)>(() async {
        final routes = <Map<String, dynamic>>[];
        final assigned = <String>{};
        final byCust = <String, Set<String>>{};
        final routeRows = await client.from('sales_routes').select('id, name').eq('org_id', orgId).order('name');
        routes.addAll(List<Map<String, dynamic>>.from(routeRows as List));
        final routeIds = [for (final r in routes) r['id'] as String];
        final stops = await Future.wait([
          for (var k = 0; k < routeIds.length; k += 150)
            client.from('route_stops').select('customer_id, route_id')
                .inFilter('route_id', routeIds.sublist(k, (k + 150).clamp(0, routeIds.length))),
        ]);
        for (final chunk in stops) {
          for (final st in chunk as List) {
            final cid = st['customer_id'] as String?;
            if (cid == null) continue;
            assigned.add(cid);
            (byCust[cid] ??= <String>{}).add('${st['route_id']}');
          }
        }
        return (routes, assigned, byCust);
      }, (<Map<String, dynamic>>[], <String>{}, <String, Set<String>>{}));

      // Load customers — pages of 1000 fetched side by side (4 at once), more one
      // after another only if the list is longer than that.
      Future<List<Map<String, dynamic>>> custPage(int i) async =>
          List<Map<String, dynamic>>.from(await client
              .from('customers')
              .select()
              .eq('org_id', orgId)
              .order('shop_name')
              .order('id')
              .range(i * 1000, i * 1000 + 999));
      const firstPages = 4;
      final pages = await Future.wait([for (var i = 0; i < firstPages; i++) custPage(i)]);
      final List<Map<String, dynamic>> rows = [for (final pg in pages) ...pg];
      var lastLen = pages.last.length;
      var nextPage = firstPages;
      while (lastLen == 1000) {
        final pg = await custPage(nextPage++);
        rows.addAll(pg);
        lastLen = pg.length;
      }

      final cfgRows = await cfgF as List;
      final cfgM = <String, String>{};
      for (final r in cfgRows) {
        if (r['branch_id'] != null) continue;
        cfgM['${r['key']}'] = '${r['value'] ?? ''}';
      }
      List<String> decodeList(String? v) {
        if (v == null || v.isEmpty) return [];
        try {
          final d = jsonDecode(v);
          if (d is List) return List<String>.from(d);
        } catch (_) {}
        return [];
      }
      var cats = decodeList(cfgM['org.categories']);
      var grps = decodeList(cfgM['org.groups']);

      // Two-way sync: any category/group already sitting on a customer (e.g.
      // set via a SQL import or the mobile app) is merged into the org master
      // so it appears in the dropdowns and in Settings. Persist back when we
      // discover values the master didn't have yet.
      final custCats = <String>{for (final c in rows) if (((c['category'] as String?)?.trim() ?? '').isNotEmpty) (c['category'] as String).trim()};
      final custGrps = <String>{for (final c in rows) if (((c['group_name'] as String?)?.trim() ?? '').isNotEmpty) (c['group_name'] as String).trim()};
      final mergedCats = ({...cats, ...custCats}.toList())..sort();
      final mergedGrps = ({...grps, ...custGrps}.toList())..sort();
      if (mergedCats.length != cats.length) { await _persistList('org.categories', mergedCats); }
      if (mergedGrps.length != grps.length) { await _persistList('org.groups', mergedGrps); }
      cats = mergedCats;
      grps = mergedGrps;

      final targetsOn = cfgM['org.customer_targets_enabled'] == 'true';
      final superviseOn = cfgM['org.customer_supervise_flow'] == 'true';
      final deactOn = cfgM['org.customer_deactivate_access'] == 'true';
      final deactUsers = (cfgM['org.customer_deactivate_users'] ?? '')
          .split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();

      // Defaults until the slower extras arrive.
      final sharedLoc = <String, String>{};
      final reviewIds = <String>{};
      final incIds = <String>{};
      final Set<String> assignedIds = {};
      final routes = <Map<String, dynamic>>[];
      final byCustomer = <String, Set<String>>{};

      setState(() {
        _customers = List<Map<String, dynamic>>.from(rows);
        _filtered = _customers;
        _categories = cats;
        _groups = grps;
        _targetsEnabled = targetsOn;
        _customerSuperviseEnabled = superviseOn;
        _deactivateAccessOn = deactOn;
        _deactivateUsers = deactUsers;
        _reviewPendingIds = reviewIds;
        _incPendingIds = incIds;
        _sharedLoc = sharedLoc;
        _assignedCustomerIds = assignedIds;
        _routes = routes;
        _routesByCustomer..clear()..addAll(byCustomer);
        _loading = false;
      });
      // Slower extras fill in now (icons, route filter data).
      final shared2 = await sharedF;
      final review2 = await reviewF;
      final inc2 = await incF;
      final rt = await routesF;
      if (!mounted) return;
      setState(() {
        _sharedLoc = shared2;
        _reviewPendingIds = review2;
        _incPendingIds = inc2;
        _assignedCustomerIds = rt.$2;
        _routes = rt.$1;
        _routesByCustomer..clear()..addAll(rt.$3);
        if (_fRoute != null && !rt.$1.any((r) => r['id'] == _fRoute)) _fRoute = null;
      });
    } catch (_) { if (mounted) setState(() => _loading = false); }
  }

  void _filter() {
    final q = _searchCtrl.text.toLowerCase();
    setState(() {
      _filtered = _customers.where((c) {
        final matchesSearch = matchesQuery(
            '${c['shop_name'] ?? ''} ${c['code'] ?? ''} ${c['phone'] ?? ''}', q);
        if (!matchesSearch) return false;
        // Route assignment filter (independent of the missing-info filter).
        if (_routeFilter == 'assigned' &&
            !_assignedCustomerIds.contains(c['id'])) {
          return false;
        }
        if (_routeFilter == 'unassigned' &&
            _assignedCustomerIds.contains(c['id'])) {
          return false;
        }
        // More filters — each narrows further (AND with everything else).
        if (_fRoute != null && !(_routesByCustomer[c['id']]?.contains(_fRoute) ?? false)) return false;
        if (_fCategory != null && (c['category'] as String?)?.trim() != _fCategory) return false;
        if (_fGroup != null && (c['group_name'] as String?)?.trim() != _fGroup) return false;
        if (_fStatus == 'active' && c['is_active'] == false) return false;
        if (_fStatus == 'inactive' && c['is_active'] != false) return false;
        final noContact =
            (c['contact_person'] as String? ?? '').trim().isEmpty;
        final noPhone = (c['phone'] as String? ?? '').trim().isEmpty;
        final hasLoc = c['latitude'] != null && c['longitude'] != null;
        switch (_missingFilter) {
          case 'contact':
            return noContact;
          case 'phone':
            return noPhone;
          case 'either':
            return noContact || noPhone;
          case 'no_location':
            return !hasLoc;
          case 'has_location':
            return hasLoc;
          case 'malformed':
            return _isMalformed(c);
          case 'supervise_pending':
            return c['supervised_at'] == null; // not yet supervised
          case 'review_pending':
            return _reviewPendingIds.contains(c['id']); // edits / field locations to review
          case 'incentive_pending':
            return _incPendingIds.contains(c['id']); // instant-incentive change waiting for supervision
          case 'shared_location':
            return _sharedLoc.containsKey(c['id']); // same spot as another customer
          default:
            return true;
        }
      }).toList();
    });
  }

  /// "More filters" panel (filter icon). Choices apply together with the
  /// Filter and Route dropdowns, e.g. Missing: Location + Route "Model Town".
  Future<void> _openMoreFilters() async {
    String? route = _fRoute, cat = _fCategory, grp = _fGroup;
    String status = _fStatus;
    String missing = _missingFilter;
    String assign = _routeFilter;
    final narrow = MediaQuery.of(context).size.width < 600;
    final apply = await showDialog<bool>(context: context, builder: (ctx) => StatefulBuilder(builder: (ctx, setD) {
      Widget pick(String label, String? value, List<(String, String)> opts, void Function(String?) on) {
        String shown = 'Any';
        for (final o in opts) { if (o.$1 == value) { shown = o.$2; break; } }
        return InkWell(
          onTap: () async {
            String q = '';
            final r = await showDialog<(bool, String?)>(context: ctx, builder: (c2) => StatefulBuilder(builder: (c2, set2) {
              final list = opts.where((o) => q.isEmpty || o.$2.toLowerCase().contains(q.toLowerCase())).toList();
              return AlertDialog(
                title: Text(label, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                contentPadding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                content: SizedBox(width: 360, height: 400, child: Column(children: [
                  TextField(autofocus: true, onChanged: (v) => set2(() => q = v),
                      decoration: const InputDecoration(hintText: 'Search…', prefixIcon: Icon(Icons.search, size: 18), isDense: true, border: OutlineInputBorder())),
                  const SizedBox(height: 6),
                  Expanded(child: ListView(children: [
                    if (q.isEmpty) ListTile(dense: true, title: const Text('Any', style: TextStyle(fontWeight: FontWeight.w600)),
                        selected: value == null, onTap: () => Navigator.pop(c2, (true, null))),
                    for (final o in list) ListTile(dense: true, title: Text(o.$2), selected: o.$1 == value,
                        trailing: o.$1 == value ? const Icon(Icons.check, size: 16) : null,
                        onTap: () => Navigator.pop(c2, (true, o.$1))),
                    if (list.isEmpty) const Padding(padding: EdgeInsets.all(16), child: Text('No match', style: TextStyle(color: AppTheme.textSecondary))),
                  ])),
                ])),
                actions: [TextButton(onPressed: () => Navigator.pop(c2), child: const Text('Close'))],
              );
            }));
            if (r != null && r.$1) setD(() => on(r.$2));
          },
          child: InputDecorator(
            decoration: InputDecoration(labelText: label, isDense: true, border: const OutlineInputBorder(),
                suffixIcon: const Icon(Icons.arrow_drop_down)),
            child: Text(shown, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontWeight: value == null ? FontWeight.w400 : FontWeight.w700)),
          ),
        );
      }
      final routeOpts = <(String, String)>[
        for (final r in _routes)
          ('${r['id']}', '${r['name'] ?? ''}  (${_routesByCustomer.values.where((s) => s.contains(r['id'])).length})'),
      ];
      final missingOpts = _missingLabels.entries.where((e) => e.key != 'all').map((e) => (e.key, e.value)).toList();
      return AlertDialog(
        insetPadding: EdgeInsets.symmetric(horizontal: narrow ? 12 : 40, vertical: 24),
        title: const Row(children: [Icon(Icons.filter_list, size: 20), SizedBox(width: 8), Text('Filters', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800))]),
        content: SizedBox(width: narrow ? MediaQuery.of(ctx).size.width : 440, child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('All filters work together — e.g. "Missing: Location" + a route shows only that route\'s customers without a location.',
              style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
          const SizedBox(height: 14),
          pick('Show', missing == 'all' ? null : missing, missingOpts, (v) => missing = v ?? 'all'),
          const SizedBox(height: 14),
          const Text('Route assignment', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
          const SizedBox(height: 6),
          SizedBox(width: double.infinity, child: SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'all', label: Text('All')),
              ButtonSegment(value: 'assigned', label: Text('Assigned')),
              ButtonSegment(value: 'unassigned', label: Text('Not assigned')),
            ],
            selected: {assign},
            showSelectedIcon: false,
            onSelectionChanged: (v) => setD(() { assign = v.first; if (assign == 'unassigned') route = null; }),
          )),
          const SizedBox(height: 14),
          pick('Route', route, routeOpts, (v) { route = v; if (v != null && assign == 'unassigned') assign = 'all'; }),
          const SizedBox(height: 12),
          pick('Category', cat, [for (final c in _categories) (c, c)], (v) => cat = v),
          const SizedBox(height: 12),
          pick('Group', grp, [for (final g in _groups) (g, g)], (v) => grp = v),
          const SizedBox(height: 14),
          const Text('Status', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
          const SizedBox(height: 6),
          SizedBox(width: double.infinity, child: SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'all', label: Text('All')),
              ButtonSegment(value: 'active', label: Text('Active')),
              ButtonSegment(value: 'inactive', label: Text('Inactive')),
            ],
            selected: {status},
            showSelectedIcon: false,
            onSelectionChanged: (v) => setD(() => status = v.first),
          )),
        ]))),
        actions: [
          TextButton(onPressed: () => setD(() { route = null; cat = null; grp = null; status = 'all'; missing = 'all'; assign = 'all'; }), child: const Text('Reset')),
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Apply')),
        ],
      );
    }));
    if (apply != true) return;
    setState(() { _fRoute = route; _fCategory = cat; _fGroup = grp; _fStatus = status; _missingFilter = missing; _routeFilter = assign; });
    _filter();
  }

  /// Heuristic for junk contact/phone data (distinct from simply missing):
  ///   • phone present but not a plausible number — contains a '.', or its
  ///     digit count falls outside 10–13 (PK mobile/landline range); or
  ///   • contact_person present but contains no letters at all (a number or
  ///     phone dumped into the name field).
  bool _isMalformed(Map<String, dynamic> c) {
    final phone = (c['phone'] as String? ?? '').trim();
    final contact = (c['contact_person'] as String? ?? '').trim();
    if (phone.isNotEmpty) {
      if (phone.contains('.')) return true;
      final digits = phone.replaceAll(RegExp(r'[^0-9]'), '');
      if (digits.length < 10 || digits.length > 13) return true;
    }
    if (contact.isNotEmpty && !RegExp(r'[A-Za-z]').hasMatch(contact)) {
      return true;
    }
    return false;
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating),
    );
  }

  /// Opens Google Maps (new browser tab) centered on the customer's coords.
  void _openLocation(double lat, double lng) {
    html.window.open(
      'https://www.google.com/maps/search/?api=1&query=$lat,$lng',
      '_blank',
    );
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      color: AppTheme.background,
      padding: EdgeInsets.all(MediaQuery.of(context).size.width < 700 ? 16 : 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(spacing: 8, runSpacing: 8, alignment: WrapAlignment.spaceBetween, crossAxisAlignment: WrapCrossAlignment.center, children: [
            Text('Customers', style: TextStyle(fontSize: MediaQuery.of(context).size.width < 600 ? 22 : 28, fontWeight: FontWeight.w800)),
            if (!widget.crmMode) Wrap(spacing: 8, runSpacing: 8, children: [
              OutlinedButton.icon(
                onPressed: () => context.push('/customers/import'),
                icon: const Icon(Icons.upload_file, size: 18),
                label: const Text('Bulk Import'),
              ),
              ElevatedButton.icon(
                onPressed: () => _showDialog(context, null),
                icon: const Icon(Icons.add, size: 18),
                label: const Text('Add Customer'),
              ),
            ]),
          ]),
          const SizedBox(height: 8),
          Row(children: [
            Text('${_filtered.length} customers', style: const TextStyle(color: AppTheme.textSecondary)),
            if (!widget.crmMode && _customerSuperviseEnabled && _canDeactivateCustomer(ref.watch(currentUserProvider)?.role)) ...[
              () {
                final pending = _customers.where((c) => c['supervised_at'] == null).length;
                if (pending == 0) return const SizedBox.shrink();
                return Padding(padding: const EdgeInsets.only(left: 12), child: TextButton.icon(
                  onPressed: _superviseAllPending,
                  icon: Icon(Icons.verified_user_outlined, size: 16, color: Colors.amber.shade800),
                  label: Text('Supervise all pending ($pending)', style: TextStyle(fontSize: 12, color: Colors.amber.shade800)),
                ));
              }(),
            ],
            if (_canBulk && _selectedIds.isNotEmpty) ...[
              const Spacer(),
              TextButton.icon(
                onPressed: () => setState(() => _selectedIds.clear()),
                icon: const Icon(Icons.clear, size: 16),
                label: Text('Clear (${_selectedIds.length})'),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: _bulkLines,
                icon: const Icon(Icons.layers_outlined, size: 18),
                label: Text('Product lines (${_selectedIds.length})'),
              ),
              const SizedBox(width: 8),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger),
                onPressed: _bulkDelete,
                icon: const Icon(Icons.delete_outline, size: 18),
                label: Text('Delete selected (${_selectedIds.length})'),
              ),
            ],
          ]),
          const SizedBox(height: 16),
          Row(children: [
            Expanded(
              child: TextField(
                controller: _searchCtrl,
                decoration: const InputDecoration(
                  hintText: 'Search by name, code or phone...',
                  prefixIcon: Icon(Icons.search),
                ),
              ),
            ),
            const SizedBox(width: 8),
            // Red count = customers with changes waiting for review; tapping the
            // chip next to it shows just those.
            Badge(
              isLabelVisible: !widget.crmMode && _reviewPendingIds.isNotEmpty,
              backgroundColor: AppTheme.danger,
              alignment: AlignmentDirectional.topStart,
              offset: const Offset(-6, -6),
              label: Text('${_reviewPendingIds.length}'),
              child: Badge(
                isLabelVisible: _moreFilterCount > 0,
                label: Text('$_moreFilterCount'),
                child: IconButton.outlined(
                  tooltip: _reviewPendingIds.isNotEmpty
                      ? 'Filters — ${_reviewPendingIds.length} customer${_reviewPendingIds.length == 1 ? '' : 's'} with changes to review'
                      : 'Filters',
                  onPressed: _openMoreFilters,
                  icon: Icon(Icons.filter_list, color: _moreFilterCount > 0 ? AppTheme.primary : null),
                ),
              ),
            ),
            if (!widget.crmMode && _reviewPendingIds.isNotEmpty && _missingFilter != 'review_pending') ...[
              const SizedBox(width: 8),
              ActionChip(
                avatar: const Icon(Icons.rate_review_outlined, size: 16, color: AppTheme.danger),
                label: Text('${_reviewPendingIds.length} to review',
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.danger)),
                side: BorderSide(color: AppTheme.danger.withOpacity(0.4)),
                backgroundColor: AppTheme.danger.withOpacity(0.06),
                onPressed: () { setState(() => _missingFilter = 'review_pending'); _filter(); },
              ),
            ],
            if (!widget.crmMode && _incPendingIds.isNotEmpty && _missingFilter != 'incentive_pending') ...[
              const SizedBox(width: 8),
              ActionChip(
                avatar: Icon(Icons.price_check_outlined, size: 16, color: Colors.amber.shade800),
                label: Text('${_incPendingIds.length} incentive to supervise',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Colors.amber.shade800)),
                side: BorderSide(color: Colors.amber.shade700.withOpacity(0.5)),
                backgroundColor: Colors.amber.shade700.withOpacity(0.08),
                onPressed: () { setState(() => _missingFilter = 'incentive_pending'); _filter(); },
              ),
            ],
          ]),
          if (_moreFilterCount > 0) Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Wrap(spacing: 6, runSpacing: 6, children: [
              if (_missingFilter != 'all') InputChip(label: Text(_missingLabels[_missingFilter] ?? _missingFilter, style: const TextStyle(fontSize: 12)),
                onDeleted: () { setState(() => _missingFilter = 'all'); _filter(); }),
              if (_routeFilter != 'all') InputChip(label: Text(_routeFilter == 'assigned' ? 'Assigned to a route' : 'Route not assigned', style: const TextStyle(fontSize: 12)),
                onDeleted: () { setState(() => _routeFilter = 'all'); _filter(); }),
              if (_fRoute != null) InputChip(
                label: Text('Route: ${_routes.firstWhere((r) => r['id'] == _fRoute, orElse: () => {'name': '?'})['name']}', style: const TextStyle(fontSize: 12)),
                onDeleted: () { setState(() => _fRoute = null); _filter(); }),
              if (_fCategory != null) InputChip(label: Text('Category: $_fCategory', style: const TextStyle(fontSize: 12)),
                onDeleted: () { setState(() => _fCategory = null); _filter(); }),
              if (_fGroup != null) InputChip(label: Text('Group: $_fGroup', style: const TextStyle(fontSize: 12)),
                onDeleted: () { setState(() => _fGroup = null); _filter(); }),
              if (_fStatus != 'all') InputChip(label: Text(_fStatus == 'active' ? 'Active only' : 'Inactive only', style: const TextStyle(fontSize: 12)),
                onDeleted: () { setState(() => _fStatus = 'all'); _filter(); }),
              TextButton(onPressed: () { setState(() { _fRoute = null; _fCategory = null; _fGroup = null; _fStatus = 'all'; _missingFilter = 'all'; _routeFilter = 'all'; }); _filter(); },
                  child: const Text('Clear all', style: TextStyle(fontSize: 12))),
            ]),
          ),
          const SizedBox(height: 16),
          if (_loading)
            const Center(child: CircularProgressIndicator())
          else if (MediaQuery.of(context).size.width < 700)
            Expanded(child: _mobileList())
          else
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: AppTheme.border),
                ),
                child: HScrollOnNarrow(minWidth: 1000, child: Column(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                      decoration: const BoxDecoration(
                        color: AppTheme.background,
                        borderRadius: BorderRadius.vertical(top: Radius.circular(12)),
                      ),
                      child: Row(children: [
                        if (_canBulk)
                          SizedBox(width: 40, child: Checkbox(
                            value: _allFilteredSelected,
                            tristate: true,
                            onChanged: (v) => setState(() {
                              if (_allFilteredSelected) {
                                for (final c in _filtered) { _selectedIds.remove(c['id'] as String); }
                              } else {
                                for (final c in _filtered) { _selectedIds.add(c['id'] as String); }
                              }
                            }),
                          )),
                        const Expanded(flex: 1, child: Text('Code', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
                        const Expanded(flex: 3, child: Text('Customer Name', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
                        const Expanded(flex: 2, child: Text('Contact', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
                        const Expanded(flex: 2, child: Text('Phone', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
                        const Expanded(flex: 2, child: Text('Category', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
                        SizedBox(width: widget.crmMode ? 56 : 264),
                      ]),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: ListView.separated(
                        itemCount: _filtered.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (_, i) {
                          final c = _filtered[i];
                          return Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                            child: Row(children: [
                              if (_canBulk)
                                SizedBox(width: 40, child: Checkbox(
                                  value: _selectedIds.contains(c['id'] as String),
                                  onChanged: (v) => setState(() {
                                    if (v == true) {
                                      _selectedIds.add(c['id'] as String);
                                    } else {
                                      _selectedIds.remove(c['id'] as String);
                                    }
                                  }),
                                )),
                              Expanded(flex: 1, child: Text(c['code'] as String? ?? '', style: const TextStyle(fontWeight: FontWeight.w600, color: AppTheme.primary))),
                              Expanded(flex: 3, child: Row(children: [
                                Flexible(child: Text(c['shop_name'] as String? ?? '', style: const TextStyle(fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis)),
                                if (!(c['is_active'] as bool? ?? true))
                                  Container(
                                    margin: const EdgeInsets.only(left: 6),
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                    decoration: BoxDecoration(color: AppTheme.danger.withOpacity(0.12), borderRadius: BorderRadius.circular(4)),
                                    child: Text('Deactivated', style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: AppTheme.danger)),
                                  ),
                                if (c['latitude'] != null && c['longitude'] != null)
                                  _sharedLoc.containsKey(c['id'])
                                      ? Tooltip(
                                          message: 'Same location as: ${_sharedLoc[c['id']]}',
                                          child: Container(
                                            margin: const EdgeInsets.only(left: 6),
                                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                            decoration: BoxDecoration(color: Colors.deepOrange.withOpacity(0.12), borderRadius: BorderRadius.circular(4)),
                                            child: const Row(mainAxisSize: MainAxisSize.min, children: [
                                              Icon(Icons.wrong_location_outlined, size: 12, color: Colors.deepOrange),
                                              SizedBox(width: 3),
                                              Text('Same location', style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: Colors.deepOrange)),
                                            ]),
                                          ),
                                        )
                                      : const Padding(
                                          padding: EdgeInsets.only(left: 6),
                                          child: Icon(Icons.location_on, size: 14, color: AppTheme.success),
                                        ),
                                if (!widget.crmMode && _customerSuperviseEnabled && c['supervised_at'] == null)
                                  Tooltip(
                                    message: _superviseHint(c),
                                    child: InkWell(
                                      onTap: () => _showSuperviseCheck(c),
                                      borderRadius: BorderRadius.circular(4),
                                      child: Container(
                                        margin: const EdgeInsets.only(left: 6),
                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                        decoration: BoxDecoration(color: Colors.amber.shade700.withOpacity(0.14), borderRadius: BorderRadius.circular(4)),
                                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                                          Text('Supervision pending', style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w700, color: Colors.amber.shade800)),
                                          if (_superviseGaps(c).isNotEmpty) ...[
                                            const SizedBox(width: 4),
                                            Icon(Icons.error_outline, size: 11, color: AppTheme.danger),
                                          ],
                                        ]),
                                      ),
                                    ),
                                  ),
                              ])),
                              Expanded(flex: 2, child: Text(c['contact_person'] as String? ?? '-', style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13))),
                              Expanded(flex: 2, child: Text(c['phone'] as String? ?? '-', style: const TextStyle(fontSize: 13))),
                              Expanded(flex: 2, child: Text(c['category'] as String? ?? '-', style: const TextStyle(fontSize: 13))),
                              SizedBox(width: widget.crmMode ? 56 : 264, child: Row(children: [
                                if (!widget.crmMode && c['latitude'] != null && c['longitude'] != null)
                                  IconButton(
                                    icon: const Icon(Icons.place, size: 18, color: AppTheme.primary),
                                    tooltip: 'Show location',
                                    onPressed: () => _openLocation(
                                      (c['latitude'] as num).toDouble(),
                                      (c['longitude'] as num).toDouble(),
                                    ),
                                  ),
                                IconButton(
                                  icon: _with360Dot(c, const Icon(Icons.account_circle_outlined, size: 18, color: AppTheme.primary)),
                                  onPressed: () => _open360(c),
                                  tooltip: _reviewPendingIds.contains(c['id']) ? 'Customer 360 — changes to review' : (_incPendingIds.contains(c['id']) ? 'Customer 360 — incentive change to supervise' : 'Customer 360'),
                                ),
                                if (!widget.crmMode)
                                  IconButton(
                                    icon: const Icon(Icons.history, size: 18, color: AppTheme.success),
                                    onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                                      builder: (_) => CustomerHistoryScreen(
                                        customerId: c['id'] as String,
                                        customerName: c['shop_name'] as String? ?? '',
                                        customerCode: c['code'] as String?,
                                      ),
                                    )),
                                    tooltip: 'View History',
                                  ),
                                if (!widget.crmMode && _customerSuperviseEnabled && c['supervised_at'] == null && _canDeactivateCustomer(ref.watch(currentUserProvider)?.role))
                                  IconButton(
                                    icon: const Icon(Icons.verified_user_outlined, size: 18, color: AppTheme.primary),
                                    tooltip: 'Check and supervise',
                                    onPressed: () => _showSuperviseCheck(c),
                                  ),
                                if (!widget.crmMode)
                                  IconButton(icon: const Icon(Icons.edit_outlined, size: 18), onPressed: () => _showDialog(context, c)),
                                if (!widget.crmMode && _canToggleActive())
                                  IconButton(
                                    icon: Icon(
                                      (c['is_active'] as bool? ?? true)
                                          ? Icons.block
                                          : Icons.check_circle_outline,
                                      size: 18,
                                      color: (c['is_active'] as bool? ?? true)
                                          ? AppTheme.danger
                                          : AppTheme.success,
                                    ),
                                    onPressed: () => _toggleCustomerActive(c),
                                    tooltip: (c['is_active'] as bool? ?? true)
                                        ? 'Deactivate'
                                        : 'Activate',
                                  ),
                                if (!widget.crmMode && _canDeleteCustomer(ref.watch(currentUserProvider)?.role))
                                  IconButton(icon: const Icon(Icons.delete_outline, size: 18, color: AppTheme.danger), onPressed: () => _delete(c['id'] as String)),
                              ])),
                            ]),
                          );
                        },
                      ),
                    ),
                  ],
                )),
              ),
            ),
        ],
      ),
    );
  }

  /// Phone layout: one card per customer; actions in a ⋮ menu.
  Widget _mobileList() {
    final role = ref.watch(currentUserProvider)?.role;
    if (_filtered.isEmpty) {
      return const Center(child: Text('No customers', style: TextStyle(color: AppTheme.textSecondary)));
    }
    return ListView.separated(
      itemCount: _filtered.length,
      separatorBuilder: (_, __) => const SizedBox(height: 8),
      itemBuilder: (_, i) {
        final c = _filtered[i];
        final active = c['is_active'] as bool? ?? true;
        final hasLoc = c['latitude'] != null && c['longitude'] != null;
        final pending = !widget.crmMode && _customerSuperviseEnabled && c['supervised_at'] == null;
        final sub = [c['contact_person'], c['phone']].where((x) => x != null && '$x'.trim().isNotEmpty).join(' · ');
        return Material(
          color: Colors.white,
          borderRadius: BorderRadius.circular(12),
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => _open360(c),
            child: Container(
              padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
              decoration: BoxDecoration(borderRadius: BorderRadius.circular(12), border: Border.all(color: AppTheme.border)),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (_canBulk) Checkbox(
                  visualDensity: VisualDensity.compact,
                  value: _selectedIds.contains(c['id'] as String),
                  onChanged: (v) => setState(() { if (v == true) { _selectedIds.add(c['id'] as String); } else { _selectedIds.remove(c['id'] as String); } }),
                ),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    if ((c['code'] as String? ?? '').isNotEmpty) Padding(padding: const EdgeInsets.only(right: 6),
                        child: Text(c['code'] as String, style: const TextStyle(fontWeight: FontWeight.w700, color: AppTheme.primary, fontSize: 12.5))),
                    Expanded(child: Text(c['shop_name'] as String? ?? '', maxLines: 2, overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14, color: active ? AppTheme.textPrimary : AppTheme.textSecondary))),
                  ]),
                  if (sub.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 2),
                      child: Text(sub, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
                  const SizedBox(height: 6),
                  Wrap(spacing: 6, runSpacing: 4, children: [
                    if ((c['category'] as String? ?? '').isNotEmpty) _tag(c['category'] as String, AppTheme.primary),
                    if (hasLoc) _tag('Location', AppTheme.success, icon: Icons.location_on) else _tag('No location', AppTheme.textSecondary, icon: Icons.location_off),
                    if (!active) _tag('Deactivated', AppTheme.danger),
                    if (pending)
                      InkWell(
                        onTap: () => _showSuperviseCheck(c),
                        child: _tag(
                            _superviseGaps(c).isEmpty ? 'Supervision pending' : 'Supervision pending · ${_superviseGaps(c).join(', ')}',
                            Colors.amber.shade800),
                      ),
                    if (_reviewPendingIds.contains(c['id'])) _tag('Changes to review', AppTheme.danger, icon: Icons.circle),
                    if (_incPendingIds.contains(c['id'])) _tag('Incentive change to supervise', Colors.amber.shade800),
                    if (_sharedLoc.containsKey(c['id']))
                      Tooltip(message: 'Same location as: ${_sharedLoc[c['id']]}',
                          child: _tag('Same location', Colors.deepOrange, icon: Icons.wrong_location_outlined)),
                  ]),
                ])),
                PopupMenuButton<String>(
                  onSelected: (v) {
                    switch (v) {
                      case 'map': _openLocation((c['latitude'] as num).toDouble(), (c['longitude'] as num).toDouble()); break;
                      case 'history': Navigator.of(context).push(MaterialPageRoute(builder: (_) => CustomerHistoryScreen(
                          customerId: c['id'] as String, customerName: c['shop_name'] as String? ?? '', customerCode: c['code'] as String?))); break;
                      case 'edit': _showDialog(context, c); break;
                      case 'supervise': _superviseCustomer(c); break;
                      case 'toggle': _toggleCustomerActive(c); break;
                      case 'delete': _delete(c['id'] as String); break;
                    }
                  },
                  itemBuilder: (_) => [
                    if (!widget.crmMode && hasLoc) const PopupMenuItem(value: 'map', child: Text('Show location')),
                    if (!widget.crmMode) const PopupMenuItem(value: 'history', child: Text('View history')),
                    if (!widget.crmMode) const PopupMenuItem(value: 'edit', child: Text('Edit')),
                    if (pending && _canDeactivateCustomer(role)) const PopupMenuItem(value: 'supervise', child: Text('Supervise')),
                    if (!widget.crmMode && _canToggleActive()) PopupMenuItem(value: 'toggle', child: Text(active ? 'Deactivate' : 'Activate')),
                    if (!widget.crmMode && _canDeleteCustomer(role)) const PopupMenuItem(value: 'delete', child: Text('Delete', style: TextStyle(color: AppTheme.danger))),
                  ],
                ),
              ]),
            ),
          ),
        );
      },
    );
  }

  Widget _tag(String t, Color c, {IconData? icon}) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(color: c.withOpacity(0.10), borderRadius: BorderRadius.circular(10)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (icon != null) ...[Icon(icon, size: 11, color: c), const SizedBox(width: 3)],
          Text(t, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: c)),
        ]),
      );

  bool _canDeleteCustomer(WebUserRole? role) =>
      role == WebUserRole.masterAdmin;

  bool _canDeactivateCustomer(WebUserRole? role) =>
      role == WebUserRole.masterAdmin || role == WebUserRole.admin;

  /// Deactivate / activate: admins always; when "Customer deactivation access"
  /// is ON in Admin Settings, also the users picked there.
  bool _canToggleActive() {
    final u = ref.read(currentUserProvider);
    if (u == null) return false;
    if (u.role == WebUserRole.masterAdmin || u.role == WebUserRole.admin || u.role == WebUserRole.superAdmin) return true;
    return _deactivateAccessOn && _deactivateUsers.contains(u.id);
  }

  Future<void> _toggleCustomerActive(Map<String, dynamic> c) async {
    final newVal = !(c['is_active'] as bool? ?? true);
    try {
      await Supabase.instance.client
          .from('customers')
          .update({'is_active': newVal}).eq('id', c['id']);
      _showSnack(newVal ? 'Customer activated' : 'Customer deactivated');
      _load();
    } catch (e) {
      _showSnack(friendlyError(newVal ? 'Could not activate' : 'Could not deactivate', e));
    }
  }

  // What an admin looks at before supervising a new customer.
  List<String> _superviseGaps(Map<String, dynamic> c) {
    bool blank(String k) => '${c[k] ?? ''}'.trim().isEmpty;
    return [
      if (c['latitude'] == null || c['longitude'] == null) 'no location',
      if (blank('phone')) 'no phone',
      if (blank('contact_person')) 'no contact person',
      if (blank('category')) 'no category',
    ];
  }

  String _superviseHint(Map<String, dynamic> c) {
    final gaps = _superviseGaps(c);
    return 'New customer, not yet checked by an admin.\n'
        '${gaps.isEmpty ? 'Phone, contact, category and location are filled in.' : 'Missing: ${gaps.join(', ')}.'}\n'
        'Click to see what to check and to supervise.';
  }

  Future<void> _showSuperviseCheck(Map<String, dynamic> c) async {
    bool has(String k) => '${c[k] ?? ''}'.trim().isNotEmpty;
    final hasLoc = c['latitude'] != null && c['longitude'] != null;
    final added = DateTime.tryParse('${c['created_at'] ?? ''}')?.toLocal();
    Widget line(String label, bool ok, String value) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(ok ? Icons.check_circle : Icons.error_outline, size: 18, color: ok ? AppTheme.success : AppTheme.danger),
            const SizedBox(width: 8),
            SizedBox(width: 110, child: Text(label, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13))),
            Expanded(child: Text(value, style: TextStyle(fontSize: 13, color: ok ? AppTheme.textPrimary : AppTheme.danger))),
          ]),
        );
    final user = ref.read(currentUserProvider);
    final canSupervise = _canDeactivateCustomer(user?.role);
    final go = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${c['shop_name'] ?? 'Customer'}'),
        content: SizedBox(
          width: 440,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text(
                'This customer was added and no admin has checked it yet. Look at the details below, fix anything wrong with Edit, then Supervise.',
                style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
            const SizedBox(height: 12),
            if (added != null) line('Added', true, '${added.day}/${added.month}/${added.year}'),
            line('Shop name', has('shop_name'), has('shop_name') ? '${c['shop_name']}' : 'Missing'),
            line('Contact', has('contact_person'), has('contact_person') ? '${c['contact_person']}' : 'Missing'),
            line('Phone', has('phone'), has('phone') ? '${c['phone']}' : 'Missing'),
            line('Category', has('category'), has('category') ? '${c['category']}' : 'Missing'),
            line('Location', hasLoc, hasLoc ? 'Pinned on the map (use the pin icon to look)' : 'Not set: visits cannot be verified'),
            const SizedBox(height: 8),
            const Text('Also worth a look: duplicate of an existing shop (same name or same location), price list and credit terms in Customer 360.',
                style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(), child: const Text('Close')),
          OutlinedButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop('edit'), child: const Text('Edit')),
          if (canSupervise)
            ElevatedButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop('ok'), child: const Text('Supervise')),
        ],
      ),
    );
    if (!mounted) return;
    if (go == 'edit') {
      _showDialog(context, c);
    } else if (go == 'ok') {
      _superviseCustomer(c);
    }
  }

  // Mark a newly-created customer as supervised (admin / master admin only).
  // Clears it from the Sales → Customers menu pendency counter.
  Future<void> _superviseCustomer(Map<String, dynamic> c) async {
    final user = ref.read(currentUserProvider);
    try {
      await Supabase.instance.client.from('customers').update({
        'supervised_by': user?.id,
        'supervised_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', c['id']);
      ref.invalidate(customerSupervisePendingProvider);
      _showSnack('Customer supervised');
      _load();
    } catch (e) {
      _showSnack('Failed: ${e.toString().split('\n').first}');
    }
  }

  Future<void> _superviseAllPending() async {
    final user = ref.read(currentUserProvider);
    final pending = _customers.where((c) => c['supervised_at'] == null).toList();
    if (pending.isEmpty) return;
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Supervise all pending?'),
      content: Text('Mark all ${pending.length} unsupervised customer(s) as supervised?'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Supervise all')),
      ],
    ));
    if (ok != true) return;
    try {
      await Supabase.instance.client.from('customers').update({
        'supervised_by': user?.id,
        'supervised_at': DateTime.now().toUtc().toIso8601String(),
      }).filter('supervised_at', 'is', null).eq('org_id', user?.orgId ?? '');
      ref.invalidate(customerSupervisePendingProvider);
      _showSnack('Supervised ${pending.length} customer(s)');
      _load();
    } catch (e) {
      _showSnack('Failed: ${e.toString().split('\n').first}');
    }
  }

  // A customer with ANY ledger/transaction footprint must never be deleted —
  // deleting would orphan invoices, receipts and GL lines (or silently succeed
  // if no FK protects the row). Returns the first table that references it, else
  // null. Checked before every delete; deactivate such customers instead.
  Future<String?> _customerTransactionBlock(String id) async {
    final client = Supabase.instance.client;
    Future<bool> has(String table, String col) async {
      try {
        final r = await client.from(table).select('id').eq(col, id).limit(1);
        return (r as List).isNotEmpty;
      } catch (_) { return false; } // missing table/column → not a blocker
    }
    if (await has('sales_invoices', 'customer_id')) return 'a Sales Invoice';
    if (await has('sales_orders', 'customer_id')) return 'a Sales Order';
    if (await has('sales_return_invoices', 'customer_id')) return 'a Sales Return';
    if (await has('deliveries', 'customer_id')) return 'a Delivery Order';
    if (await has('receipt_vouchers', 'customer_id')) return 'a Receipt Voucher';
    if (await has('crv_voucher_lines', 'account_id')) return 'a cash receipt';
    if (await has('journal_lines', 'party_id')) return 'a ledger entry';
    return null;
  }

  Future<void> _delete(String id) async {
    final block = await _customerTransactionBlock(id);
    if (block != null) {
      _showSnack('Cannot delete: this customer has $block in the ledger. Deactivate it instead.');
      return;
    }
    final confirm = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Delete Customer'),
        content: const Text('Are you sure you want to delete this customer?'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger),
            onPressed: () => Navigator.of(context, rootNavigator: true).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirm == true) {
      try {
        await Supabase.instance.client.from('customers').delete().eq('id', id);
        _showSnack('Customer deleted');
        _load();
      } catch (e) {
        _showSnack('Cannot delete: this customer is referenced by transactions. Deactivate it instead.');
      }
    }
  }

  /// Sets which product lines the selected shops carry (check / uncheck, or back to the group's default).
  Future<void> _bulkLines() async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null || _selectedIds.isEmpty) return;
    final rules = await ProductLinesRepo.loadRules(orgId);
    if (!mounted) return;
    if (rules.activeLines.isEmpty) {
      _showSnack('There are no product lines yet. Create them under Intelligence > Product Lines.');
      return;
    }
    final ids = _selectedIds.toList();
    final choices = await showBulkLinesDialog(context, lines: rules.activeLines, count: ids.length);
    if (choices == null) return;
    try {
      await ProductLinesRepo.bulkSet(orgId: orgId, customerIds: ids, choices: choices);
      _showSnack('Product lines updated for ${ids.length} shop${ids.length == 1 ? '' : 's'}');
    } catch (e) {
      _showSnack('Failed: ${e.toString().split('\n').first}');
    }
  }

  /// Bulk-delete the currently selected customers. Deletes per-id so one row
  /// that can't be removed (e.g. it has transactions / FK references) doesn't
  /// block the rest; reports how many succeeded and how many were blocked.
  Future<void> _bulkDelete() async {
    final ids = _selectedIds.toList();
    if (ids.isEmpty) return;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Delete Customers'),
        content: Text('Delete ${ids.length} selected customer(s)? This cannot be undone.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger),
            onPressed: () => Navigator.of(context, rootNavigator: true).pop(true),
            child: Text('Delete ${ids.length}'),
          ),
        ],
      ),
    );
    if (confirm != true) return;
    int ok = 0, blocked = 0;
    for (final id in ids) {
      // Skip any customer with ledger activity — never orphan transactions.
      if (await _customerTransactionBlock(id) != null) { blocked++; continue; }
      try {
        await Supabase.instance.client.from('customers').delete().eq('id', id);
        ok++;
      } catch (_) {
        blocked++; // FK: customer has linked transactions
      }
    }
    if (!mounted) return;
    setState(() => _selectedIds.clear());
    _showSnack(blocked == 0
        ? '$ok customer(s) deleted'
        : '$ok deleted · $blocked could not be deleted (have linked records)');
    _load();
  }

  /// Generate the next available zero-padded numeric customer code for this org.
  /// Strategy (per requirements): take the largest existing PURELY NUMERIC code,
  /// add 1, and skip any value already taken (manual or auto share one space).
  /// Width is padded to the longest existing numeric code (min 6), so codes sort
  /// and read consistently. Re-checks the DB live so two near-simultaneous
  /// creates are unlikely to collide; the insert's uniqueness is the final guard.
  Future<String?> _generateCustomerCode() async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) { _showSnack('No org — please re-login'); return null; }
    try {
      // Pull all existing codes fresh (don't rely only on the in-memory list).
      final rows = await Supabase.instance.client
          .from('customers').select('code').eq('org_id', orgId);
      final taken = <String>{};
      int maxNum = 0;
      int width = 6;
      for (final r in (rows as List)) {
        final code = (r['code'] ?? '').toString().trim();
        if (code.isEmpty) continue;
        taken.add(code);
        // Only purely-numeric codes participate in the max/width computation.
        if (RegExp(r'^\d+$').hasMatch(code)) {
          final n = int.tryParse(code) ?? 0;
          if (n > maxNum) maxNum = n;
          if (code.length > width) width = code.length;
        }
      }
      // Advance past any already-taken value (covers manual codes in the range).
      int candidate = maxNum + 1;
      String code = candidate.toString().padLeft(width, '0');
      while (taken.contains(code) || taken.contains(candidate.toString())) {
        candidate++;
        code = candidate.toString().padLeft(width, '0');
      }
      return code;
    } catch (e) {
      _showSnack(friendlyError('Could not generate code', e));
      return null;
    }
  }

  String _norm(dynamic v) {
    if (v == null) return '';
    if (v is num) return v.toString();
    return v.toString().trim();
  }

  /// Logs a customer edit into the shared voucher_audit_log (voucher_type
  /// 'CUSTOMER'), recording which fields changed. Best-effort; never blocks
  /// the save.
  Widget _with360Dot(Map<String, dynamic> c, Widget icon) {
    if (!_reviewPendingIds.contains(c['id']) && !_incPendingIds.contains(c['id'])) return icon;
    return Stack(clipBehavior: Clip.none, children: [
      icon,
      Positioned(right: -2, top: -2, child: Container(width: 8, height: 8,
          decoration: BoxDecoration(color: AppTheme.danger, shape: BoxShape.circle,
              border: Border.all(color: Colors.white, width: 1.2)))),
    ]);
  }

  Future<void> _open360(Map<String, dynamic> c) async {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => Customer360Screen(customer: c)));
    // Supervised inside? Refresh the dots + menu badge.
    try {
      final orgId = ref.read(currentUserProvider)?.orgId;
      if (orgId == null) return;
      final rr = await Supabase.instance.client.from('customer_edit_reviews').select('customer_id')
          .eq('org_id', orgId).eq('status', 'pending').limit(5000);
      if (mounted) setState(() => _reviewPendingIds = {for (final x in rr as List) '${x['customer_id']}'});
      final me = ref.read(currentUserProvider)?.role;
      if (me == WebUserRole.admin || me == WebUserRole.masterAdmin || me == WebUserRole.superAdmin) {
        try {
          final ir = await Supabase.instance.client.from('customer_incentive_log').select('customer_id')
              .eq('org_id', orgId).filter('supervised_at', 'is', null).limit(5000);
          if (mounted) setState(() => _incPendingIds = {for (final x in ir as List) '${x['customer_id']}'});
        } catch (_) {}
      }
      if (mounted && _missingFilter == 'review_pending') _filter();
      ref.invalidate(customerSupervisePendingProvider);
    } catch (_) {}
  }

  Future<void> _logCustomerEdit(
      Map<String, dynamic> oldC, Map<String, dynamic> newC) async {
    const labels = {
      'shop_name': 'customer name',
      'code': 'code',
      'contact_person': 'contact',
      'phone': 'phone',
      'address': 'address',
      'category': 'category',
      'group_name': 'group',
      'credit_limit': 'credit limit',
      'ntn_gst': 'NTN',
    };
    String disp(dynamic v) {
      final s = v?.toString().trim() ?? '';
      return s.isEmpty ? '—' : s;
    }

    final changed = <String>[];
    final changeTrail = <Map<String, String>>[];
    void track(String label, dynamic oldV, dynamic newV) {
      changed.add(label);
      changeTrail
          .add({'field': label, 'from': disp(oldV), 'to': disp(newV)});
    }

    labels.forEach((k, label) {
      if (_norm(oldC[k]) != _norm(newC[k])) track(label, oldC[k], newC[k]);
    });
    if (_norm(oldC['latitude']) != _norm(newC['latitude']) ||
        _norm(oldC['longitude']) != _norm(newC['longitude'])) {
      track(
        'location',
        '${disp(oldC['latitude'])}, ${disp(oldC['longitude'])}',
        '${disp(newC['latitude'])}, ${disp(newC['longitude'])}',
      );
    }
    if (changed.isEmpty) return;

    // NOTE: the audit-trail row is written by the DB trigger
    // fn_audit_master_change on public.customers (covers web, mobile, API and
    // SQL), so we no longer insert into voucher_audit_log here.

    // Optional email alert — the Edge Function decides whether to actually
    // send, based on the org's Admin Settings toggle + recipient list.
    try {
      await Supabase.instance.client.functions.invoke(
        'notify-customer-edit',
        body: {
          'customerName': newC['shop_name'] ?? oldC['shop_name'],
          'changes': changeTrail,
        },
      );
    } catch (_) {/* alert is best-effort */}
  }

  // Persist a category/group master list to app_config (org.categories / org.groups).
  Future<void> _persistList(String key, List<String> vals) async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) return;
    try {
      await Supabase.instance.client.from('app_config').upsert(
        {'key': key, 'value': jsonEncode(vals), 'org_id': orgId},
        onConflict: 'key,org_id,branch_id',
      );
    } catch (_) {/* best-effort */}
  }

  // Add a new category/group from the customer screen and sync it to the master.
  Future<void> _addToList(String key, String value) async {
    final list = key == 'org.groups' ? _groups : _categories;
    if (value.isEmpty || list.contains(value)) return;
    setState(() { list.add(value); list.sort(); });
    await _persistList(key, list);
  }

  Future<String?> _promptNewValue(BuildContext ctx, String title) async {
    final ctrl = TextEditingController();
    // Close THIS dialog with its own context (dctx). Using the page's context
    // (ctx) here closed the Customers page behind the dialog instead — the page
    // lives in a nested navigator, the dialog on the root one — which left a
    // blank white screen.
    return showDialog<String>(context: ctx, builder: (dctx) => AlertDialog(
      title: Text(title),
      content: TextField(controller: ctrl, autofocus: true, decoration: const InputDecoration(hintText: 'Name'),
          onSubmitted: (v) => Navigator.of(dctx).pop(v.trim().isEmpty ? null : v.trim())),
      actions: [
        TextButton(onPressed: () => Navigator.of(dctx).pop(), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.of(dctx).pop(ctrl.text.trim().isEmpty ? null : ctrl.text.trim()), child: const Text('Add')),
      ],
    ));
  }

  Widget _catGroupField({required String label, required String? value, required List<String> items, required ValueChanged<String?> onChanged, required VoidCallback onAdd}) {
    return Row(children: [
      Expanded(child: DropdownButtonFormField<String>(
        key: ValueKey('$label-${items.length}'),
        value: items.contains(value) ? value : null,
        isExpanded: true,
        decoration: InputDecoration(labelText: label),
        hint: Text('Select ${label.toLowerCase()}'),
        items: items.map((c) => DropdownMenuItem(value: c, child: Text(c))).toList(),
        onChanged: onChanged,
      )),
      IconButton(icon: const Icon(Icons.add_circle_outline, color: AppTheme.primary), tooltip: 'New $label', onPressed: onAdd),
    ]);
  }

  // The Category / Group dropdowns read these master lists. They are filled at the very end of the
  // page load, so a dialog opened before then showed EMPTY dropdowns that never opened (until the
  // dialog was closed and reopened). Make sure they are loaded before the dialog is built.
  Future<void> _ensureMasterLists() async {
    if (_categories.isNotEmpty && _groups.isNotEmpty) return;
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) return;
    try {
      final rows = await Supabase.instance.client
          .from('app_config').select('key, value').eq('org_id', orgId)
          .inFilter('key', ['org.categories', 'org.groups']);
      List<String> parse(String key) {
        for (final r in rows as List) {
          if (r['key'] == key && r['value'] != null) {
            try { final d = jsonDecode(r['value'] as String); if (d is List) return List<String>.from(d); } catch (_) {}
          }
        }
        return <String>[];
      }
      final cats = {...parse('org.categories'), for (final c in _customers) if (((c['category'] as String?)?.trim() ?? '').isNotEmpty) (c['category'] as String).trim()}.toList()..sort();
      final grps = {...parse('org.groups'), for (final c in _customers) if (((c['group_name'] as String?)?.trim() ?? '').isNotEmpty) (c['group_name'] as String).trim()}.toList()..sort();
      if (!mounted) return;
      setState(() {
        if (_categories.isEmpty) _categories = cats;
        if (_groups.isEmpty) _groups = grps;
      });
    } catch (_) {/* the dropdowns just stay as they were */}
  }

  void _showDialog(BuildContext context, Map<String, dynamic>? customer) async {
    await _ensureMasterLists();
    final orgId = ref.read(currentUserProvider)?.orgId;
    final branchRows = orgId != null ? await Supabase.instance.client
        .from('branches').select().eq('org_id', orgId).eq('is_active', true).order('name') : [];
    Set<String> selectedBranches = {};
    if (customer != null && orgId != null) {
      final existing = await Supabase.instance.client
          .from('customer_branches').select('branch_id').eq('customer_id', customer['id']);
      selectedBranches = (existing as List).map((b) => b['branch_id'] as String).toSet();
    }
    // Product lines (Lights, PVC...): which ones this shop carries. Nothing is shown until lines exist.
    final lineRules = orgId != null
        ? await ProductLinesRepo.loadForCustomer(orgId, customer?['id'] as String?)
        : LineRules.empty;
    final lineOverrides = <String, bool>{...?lineRules.overrides[customer?['id']]};
    // Processor / off-site (virtual) locations don't sell to customers — keep
    // them out of the list. One already ticked on an old customer still shows,
    // so it can be unticked.
    final allBranches = (branchRows)
        .where((b) => b['is_virtual'] != true || selectedBranches.contains(b['id']))
        .toList();
    // New customers get an auto-generated code (highest + 1) up front; the
    // field is read-only. Existing customers keep their code (also read-only).
    String initialCode = customer?['code'] as String? ?? '';
    if (customer == null) {
      initialCode = await _generateCustomerCode() ?? '';
    }
    if (!mounted) return;
    final shopCtrl = TextEditingController(text: customer?['shop_name'] ?? '');
    final codeCtrl = TextEditingController(text: initialCode);
    final contactCtrl = TextEditingController(text: customer?['contact_person'] ?? '');
    final phoneCtrl = TextEditingController(text: customer?['phone'] ?? '');
    final addressCtrl = TextEditingController(text: customer?['address'] ?? '');
    final latCtrl = TextEditingController(text: customer?['latitude']?.toString() ?? '');
    final lngCtrl = TextEditingController(text: customer?['longitude']?.toString() ?? '');
    final creditLimitCtrl = TextEditingController(text: customer?['credit_limit']?.toString() ?? '');
    final targetCtrl = TextEditingController(
        text: (customer?['monthly_sale_target'] != null &&
                (customer?['monthly_sale_target'] as num) != 0)
            ? customer!['monthly_sale_target'].toString()
            : '');
    final ntnCtrl = TextEditingController(text: customer?['ntn_gst'] ?? '');
    String? category = customer?['category'] as String?;
       String? group = customer?['group_name'] as String?;
    // Discount group (Inventory → Discount Policies) — one per customer. Only
    // staff allowed to manage discounts can change it.
    final dgAccess = ref.read(accessSyncProvider);
    final canDiscGroup = dgAccess != null &&
        (dgAccess.isAdmin || dgAccess.canEditDoc('discount_policies') || dgAccess.canAddDoc('discount_policies'));
    String? discGroup = customer?['discount_group_id'] as String?;
    List<Map<String, dynamic>> discGroups = [];
    try {
      final dgOrg = ref.read(currentUserProvider)?.orgId;
      if (dgOrg != null) {
        final r = await Supabase.instance.client.from('discount_groups')
            .select('id, name, is_active').eq('org_id', dgOrg).order('name');
        discGroups = List<Map<String, dynamic>>.from(r);
      }
    } catch (_) {/* discount tables not set up yet */}
    if (!mounted) return;

    bool saving = false; // true while the save is running: button shows progress, double taps ignored
    showDialog(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(customer == null ? 'Add Customer' : 'Edit Customer'),
          content: SizedBox(
            width: 560,
            child: SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                // Basic info
                const Align(alignment: Alignment.centerLeft,
                  child: Text('Basic Info', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: AppTheme.textSecondary))),
                const SizedBox(height: 8),
                Row(children: [
                  Expanded(child: TextField(controller: shopCtrl, decoration: const InputDecoration(labelText: 'Customer Name *'))),
                  const SizedBox(width: 12),
                  Expanded(child: TextField(
                    controller: codeCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Customer Code',
                      helperText: 'Auto-filled — edit if needed',
                    ),
                  )),
                ]),
                const SizedBox(height: 12),
                Row(children: [
                  Expanded(child: TextField(controller: contactCtrl, decoration: const InputDecoration(labelText: 'Contact Person'))),
                  const SizedBox(width: 12),
                  Expanded(child: TextField(controller: phoneCtrl, decoration: const InputDecoration(labelText: 'Phone'), keyboardType: TextInputType.phone)),
                ]),
                const SizedBox(height: 12),
                // Category & Group dropdowns side-by-side, each with inline "＋ new".
                Row(children: [
                  Expanded(child: _catGroupField(
                    label: 'Category',
                    value: category,
                    items: ({..._categories, if (category != null && category!.isNotEmpty) category!}.toList()),
                    onChanged: (v) => setS(() => category = v),
                    onAdd: () async {
                      final nv = await _promptNewValue(context, 'New category');
                      if (nv != null) { await _addToList('org.categories', nv); setS(() => category = nv); }
                    },
                  )),
                  const SizedBox(width: 12),
                  Expanded(child: _catGroupField(
                    label: 'Group',
                    value: group,
                    items: ({..._groups, if (group != null && group!.isNotEmpty) group!}.toList()),
                    onChanged: (v) => setS(() => group = v),
                    onAdd: () async {
                      final nv = await _promptNewValue(context, 'New group');
                      if (nv != null) { await _addToList('org.groups', nv); setS(() => group = nv); }
                    },
                  )),
                ]),
                const SizedBox(height: 16),
                // Credit Limit
                const Align(alignment: Alignment.centerLeft,
                  child: Text('Credit Limit', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: AppTheme.textSecondary))),
                const SizedBox(height: 8),
                Row(children: [
                  Expanded(child: TextField(controller: creditLimitCtrl,
                      decoration: const InputDecoration(labelText: 'Credit Limit (optional)', hintText: 'Leave blank for no limit'),
                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))])),
                  const SizedBox(width: 12),
                  Expanded(child: TextField(controller: ntnCtrl,
                      decoration: const InputDecoration(labelText: 'NTN'))),
                ]),
                if (discGroups.isNotEmpty || discGroup != null) ...[
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String?>(
                    value: discGroups.any((g) => g['id'] == discGroup) ? discGroup : null,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: 'Discount group',
                      helperText: canDiscGroup
                          ? 'This group\'s product discounts apply to this customer'
                          : 'Only staff who manage discounts can change this',
                    ),
                    items: [
                      const DropdownMenuItem<String?>(value: null, child: Text('None')),
                      for (final g in discGroups)
                        DropdownMenuItem<String?>(
                          value: g['id'] as String,
                          child: Text('${g['name']}${g['is_active'] == false ? ' (switched off)' : ''}'),
                        ),
                    ],
                    onChanged: canDiscGroup ? (v) => setS(() => discGroup = v) : null,
                  ),
                ],
                if (_targetsEnabled) ...[
                  const SizedBox(height: 8),
                  Row(children: [
                    Expanded(child: TextField(controller: targetCtrl,
                        decoration: const InputDecoration(
                            labelText: 'Monthly Sales Target (optional)',
                            hintText: 'Target sales value per month'),
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))])),
                    const SizedBox(width: 12),
                    const Spacer(),
                  ]),
                ],
                const SizedBox(height: 16),
                // Address
                const Align(alignment: Alignment.centerLeft,
                  child: Text('Address', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: AppTheme.textSecondary))),
                const SizedBox(height: 8),
                TextField(controller: addressCtrl, decoration: const InputDecoration(labelText: 'Street Address'), maxLines: 2),
                const SizedBox(height: 16),
                // Branch assignment
                if ((allBranches).isNotEmpty)
                  StatefulBuilder(builder: (ctx2, setSB) => Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Align(alignment: Alignment.centerLeft,
                        child: Text('Branch Assignment', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: AppTheme.textSecondary))),
                      const SizedBox(height: 6),
                      Container(
                        decoration: BoxDecoration(border: Border.all(color: AppTheme.border), borderRadius: BorderRadius.circular(8)),
                        child: Column(children: (allBranches).map((b) => CheckboxListTile(
                          dense: true,
                          title: Text(b['name'] as String, style: const TextStyle(fontSize: 13)),
                          value: selectedBranches.contains(b['id'] as String),
                          onChanged: (v) => setSB(() {
                            if (v == true) {
                              selectedBranches.add(b['id'] as String);
                            } else {
                              selectedBranches.remove(b['id'] as String);
                            }
                          }),
                        )).toList()),
                      ),
                    ],
                  )),
                if (!lineRules.isEmpty) ...[
                  const SizedBox(height: 16),
                  CustomerLinesChecklist(
                    rules: lineRules,
                    group: group,
                    overrides: lineOverrides,
                    onToggle: (id, v) => setS(() => lineOverrides[id] = v),
                    onReset: () => setS(() => lineOverrides.clear()),
                  ),
                ],
                const SizedBox(height: 16),
                // Location
                Row(children: [
                  const Expanded(child: Text('Location Coordinates', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: AppTheme.textSecondary))),
                  if (customer != null)
                    TextButton.icon(
                      icon: const Icon(Icons.history, size: 16),
                      label: const Text('Location history', style: TextStyle(fontSize: 12)),
                      onPressed: () => showLocationLifecycle(ctx,
                          customerId: customer['id'] as String,
                          shopName: '${customer['shop_name'] ?? ''}',
                          currentLat: (customer['latitude'] as num?)?.toDouble(),
                          currentLng: (customer['longitude'] as num?)?.toDouble()),
                    ),
                ]),
                const SizedBox(height: 4),
                const Align(alignment: Alignment.centerLeft,
                  child: Text('Enter GPS coordinates manually or use the mobile app to set location on-site.',
                    style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
                const SizedBox(height: 8),
                Row(children: [
                  Expanded(child: TextField(
                    controller: latCtrl,
                    decoration: const InputDecoration(labelText: 'Latitude', hintText: 'e.g. 31.5204'),
                    keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                  )),
                  const SizedBox(width: 12),
                  Expanded(child: TextField(
                    controller: lngCtrl,
                    decoration: const InputDecoration(labelText: 'Longitude', hintText: 'e.g. 74.3587'),
                    keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                  )),
                ]),
                const SizedBox(height: 4),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    icon: const Icon(Icons.map_outlined, size: 16),
                    label: const Text('Open Google Maps to find coordinates', style: TextStyle(fontSize: 12)),
                    onPressed: () {
                      final lat = double.tryParse(latCtrl.text.trim());
                      final lng = double.tryParse(lngCtrl.text.trim());
                      final q = (lat != null && lng != null) ? '$lat,$lng' : '';
                      html.window.open(
                        'https://www.google.com/maps/search/?api=1&query=$q',
                        '_blank',
                      );
                    },
                  ),
                ),
                // Extra locations (Godown, Shop 2 …) — saved straight away,
                // separate from this form's Save.
                if (customer != null)
                  CustomerOtherLocations(
                    customerId: customer['id'] as String,
                    shopName: '${customer['shop_name'] ?? ''}',
                    shopCode: customer['code'] as String?,
                  ),
              ]),
            ),
          ),
          actions: [
            TextButton(onPressed: saving ? null : () => Navigator.of(ctx, rootNavigator: true).pop(), child: const Text('Cancel')),
            ElevatedButton(
              onPressed: saving ? null : () async {
                if (shopCtrl.text.trim().isEmpty || codeCtrl.text.trim().isEmpty) {
                  ScaffoldMessenger.of(ctx).showSnackBar(
                    const SnackBar(content: Text('Customer name and code are required')));
                  return;
                }
                setS(() => saving = true);
                final orgId = ref.read(currentUserProvider)?.orgId;
                final lat = double.tryParse(latCtrl.text.trim());
                final lng = double.tryParse(lngCtrl.text.trim());
                // Same coordinates as another customer? Warn (only when the location is new or changed).
                bool locWarned = false;
                if (orgId != null && lat != null && lng != null) {
                  final oldLat = (customer?['latitude'] as num?)?.toDouble();
                  final oldLng = (customer?['longitude'] as num?)?.toDouble();
                  final changed = oldLat == null || oldLng == null ||
                      (oldLat - lat).abs() > 0.0000001 || (oldLng - lng).abs() > 0.0000001;
                  if (changed) {
                    final go = await checkDuplicateLocation(ctx,
                        orgId: orgId, lat: lat, lng: lng,
                        excludeCustomerId: customer?['id'] as String?,
                        customerLabel: '${codeCtrl.text.trim()} ${shopCtrl.text.trim()}'.trim());
                    if (!go) {
                      if (ctx.mounted) setS(() => saving = false);
                      return;
                    }
                    locWarned = true;
                  }
                }
                final data = {
                  'shop_name': shopCtrl.text.trim(),
                  'code': codeCtrl.text.trim(),
                  'contact_person': contactCtrl.text.trim(),
                  'phone': phoneCtrl.text.trim(),
                  'address': addressCtrl.text.trim(),
                  'category': category,
                  'group_name': group,
                  'latitude': lat,
                  'longitude': lng,
                  'credit_limit': creditLimitCtrl.text.trim().isEmpty ? null : double.tryParse(creditLimitCtrl.text.trim()),
                  'monthly_sale_target': targetCtrl.text.trim().isEmpty ? 0 : (double.tryParse(targetCtrl.text.trim()) ?? 0),
                  'ntn_gst': ntnCtrl.text.trim().isEmpty ? null : ntnCtrl.text.trim(),
                  if (canDiscGroup && (customer == null || customer.containsKey('discount_group_id')))
                    'discount_group_id': discGroup,
                  'org_id': orgId,
                  'is_active': true,
                };
                final isNew = customer == null;
                String? savedId = customer?['id'] as String?;
                try {
                  if (isNew) {
                    // Insert; if the auto code lost a race (unique violation),
                    // regenerate the next code and retry a few times.
                    var attempt = 0;
                    while (true) {
                      final id = 'cust_${DateTime.now().millisecondsSinceEpoch}';
                      try {
                        await Supabase.instance.client.from('customers')
                            .insert({...data, 'id': id, 'updated_at': DateTime.now().toUtc().toIso8601String()});
                        savedId = id;
                        break;
                      } catch (e) {
                        final msg = e.toString().toLowerCase();
                        final isDup = msg.contains('duplicate') || msg.contains('unique') || msg.contains('23505');
                        if (isDup && attempt < 4) {
                          attempt++;
                          final regen = await _generateCustomerCode();
                          if (regen != null) data['code'] = regen;
                          continue;
                        }
                        rethrow;
                      }
                    }
                  } else {
                    await Supabase.instance.client.from('customers').update(data).eq('id', customer['id']);
                    await _logCustomerEdit(customer, data);
                  }
                  if (locWarned && savedId != null) await markLocationWarned(savedId);
                  if (!lineRules.isEmpty && savedId != null && orgId != null) {
                    try {
                      await ProductLinesRepo.saveCustomerOverrides(savedId, orgId, lineRules.overridesFor(group, lineOverrides));
                    } catch (e) {
                      _showSnack('Customer saved, but its product lines could not be saved: ${e.toString().split('\n').first}');
                    }
                  }
                  if (ctx.mounted) Navigator.of(ctx, rootNavigator: true).pop();
                  _showSnack(isNew ? 'Customer added' : 'Customer updated');
                  _load();
                } catch (e) {
                  if (ctx.mounted) {
                    setS(() => saving = false);
                    ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(
                      content: Text('Failed: ${e.toString().split('\n').first}'),
                    ));
                  }
                }
              },
              child: saving
                  ? Row(mainAxisSize: MainAxisSize.min, children: [
                      const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                      const SizedBox(width: 8),
                      Text(customer == null ? 'Adding…' : 'Saving…'),
                    ])
                  : Text(customer == null ? 'Add' : 'Save'),
            ),
          ],
        ),
      ),
    );
  }
}
