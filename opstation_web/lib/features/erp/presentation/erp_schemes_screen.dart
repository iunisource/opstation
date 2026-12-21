import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:intl/intl.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/saving_overlay.dart';
import '../../auth/auth_controller.dart';
import '../../../core/utils/friendly_error.dart';

/// Trade Schemes / Offers management. Create and manage FOC (buy X get Y free)
/// and quantity-slab discount schemes. Execution (suggest + confirm) lives on
/// the Sales Order (FOC) and Sales Invoice (discount) screens. The whole tool
/// is gated by the org.schemes_enabled admin toggle.
class ErpSchemesScreen extends ConsumerStatefulWidget {
  const ErpSchemesScreen({super.key});
  @override
  ConsumerState<ErpSchemesScreen> createState() => _ErpSchemesScreenState();
}

class _ErpSchemesScreenState extends ConsumerState<ErpSchemesScreen> {
  bool _loading = true;
  bool _enabled = false; // org.schemes_enabled
  bool _focEnabled = false; // org.foc_enabled — free units land in the FOC section
  List<Map<String, dynamic>> _schemes = [];
  List<Map<String, dynamic>> _products = [];
  List<Map<String, dynamic>> _customers = [];
  List<Map<String, dynamic>> _branches = [];
  List<Map<String, dynamic>> _users = [];
  String _search = '';
  String _typeFilter = 'all'; // all | foc | qty_slab

  String? get _orgId => ref.read(currentUserProvider)?.orgId;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final orgId = _orgId;
    if (orgId == null) return;
    setState(() => _loading = true);
    try {
      final client = Supabase.instance.client;
      final results = await Future.wait([
        client.from('app_config').select('key,value').eq('org_id', orgId).inFilter('key', ['org.schemes_enabled', 'org.foc_enabled']),
        client.from('schemes').select('*, scheme_slabs(*), scheme_products(product_id), scheme_customers(customer_id), scheme_branches(branch_id), scheme_combo_items(product_id, min_qty), scheme_promo_prices(product_id, promo_price)').eq('org_id', orgId).order('priority').order('name'),
        client.from('products').select('id, name, sku, base_uom_id').eq('org_id', orgId).eq('is_active', true).order('name').limit(10000),
        client.from('customers').select('id, shop_name, code').eq('org_id', orgId).order('shop_name').limit(10000),
        client.from('branches').select('id, name').eq('org_id', orgId).eq('is_active', true).order('name'),
        client.from('users').select('id, name, email').eq('org_id', orgId).or('role.is.null,role.neq.retailer').order('name'),
      ]);
      if (!mounted) return;
      final cfg = {for (final r in results[0] as List) r['key'] as String: (r['value'] as String? ?? '')};
      setState(() {
        _enabled = cfg['org.schemes_enabled'] == 'true';
        _focEnabled = cfg['org.foc_enabled'] == 'true';
        _schemes = List<Map<String, dynamic>>.from(results[1] as List);
        _products = List<Map<String, dynamic>>.from(results[2] as List);
        _customers = List<Map<String, dynamic>>.from(results[3] as List);
        _branches = List<Map<String, dynamic>>.from(results[4] as List);
        _users = List<Map<String, dynamic>>.from(results[5] as List);
        _loading = false;
      });
    } catch (e) {
      if (mounted) setState(() => _loading = false);
      _snack(friendlyError('Could not load schemes', e));
    }
  }

  void _snack(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating));
  }

  List<Map<String, dynamic>> get _filtered => _schemes.where((s) {
        if (_typeFilter != 'all' && s['scheme_type'] != _typeFilter) return false;
        if (_search.trim().isEmpty) return true;
        final q = _search.toLowerCase();
        return '${s['name'] ?? ''} ${s['description'] ?? ''}'.toLowerCase().contains(q);
      }).toList();

  Future<void> _openForm([Map<String, dynamic>? scheme]) async {
    final saved = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _SchemeFormDialog(
        orgId: _orgId!,
        scheme: scheme,
        products: _products,
        customers: _customers,
        branches: _branches,
        users: _users,
        createdBy: ref.read(currentUserProvider)?.id,
        focFlowEnabled: _focEnabled,
        onEnableFocFlow: _enableFocFlow,
      ),
    );
    if (saved == true) _load();
  }

  Future<void> _toggleActive(Map<String, dynamic> s) async {
    final next = !(s['is_active'] as bool? ?? true);
    try {
      await Supabase.instance.client.from('schemes').update({'is_active': next, 'updated_at': DateTime.now().toUtc().toIso8601String()}).eq('id', s['id']);
      setState(() => s['is_active'] = next);
    } catch (e) { _snack(friendlyError('That did not save', e)); }
  }

  Future<void> _delete(Map<String, dynamic> s) async {
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Delete scheme?'),
      content: Text('Delete "${s['name']}"? Past redemptions are kept for reporting; the scheme just stops being offered.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger), onPressed: () => Navigator.pop(context, true), child: const Text('Delete')),
      ],
    ));
    if (ok != true) return;
    try {
      await Supabase.instance.client.from('schemes').delete().eq('id', s['id']);
      setState(() => _schemes.removeWhere((x) => x['id'] == s['id']));
    } catch (e) { _snack(friendlyError('Could not delete', e)); }
  }

  Future<void> _setEnabled(bool v) async {
    final orgId = _orgId; if (orgId == null) return;
    setState(() => _enabled = v);
    try {
      await Supabase.instance.client.from('app_config').upsert({
        'key': 'org.schemes_enabled', 'value': v ? 'true' : 'false', 'org_id': orgId,
      }, onConflict: 'key,org_id,branch_id');
    } catch (e) {
      setState(() => _enabled = !v);
      _snack(friendlyError('Could not change the switch', e));
    }
  }

  // Enable org.foc_enabled so free units from Buy-X-Get-Y schemes are visible
  // in the FOC section of the Sales Order.
  Future<bool> _enableFocFlow() async {
    final orgId = _orgId; if (orgId == null) return false;
    try {
      await Supabase.instance.client.from('app_config').upsert({
        'key': 'org.foc_enabled', 'value': 'true', 'org_id': orgId,
      }, onConflict: 'key,org_id,branch_id');
      if (mounted) setState(() => _focEnabled = true);
      return true;
    } catch (e) {
      _snack(friendlyError('Could not enable the FOC section', e));
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: BrandSpinner());
    return Container(
      color: AppTheme.background,
      child: Column(children: [
        // Header
        Container(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
          decoration: const BoxDecoration(color: Colors.white, border: Border(bottom: BorderSide(color: AppTheme.border))),
          child: Row(children: [
            const Icon(Icons.local_offer_outlined, color: AppTheme.primary),
            const SizedBox(width: 10),
            const Text('Schemes & Offers', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            const SizedBox(width: 16),
            // Global live/off switch
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: (_enabled ? AppTheme.success : AppTheme.textSecondary).withOpacity(0.08),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: (_enabled ? AppTheme.success : AppTheme.border)),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Text(_enabled ? 'LIVE' : 'OFF', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: _enabled ? AppTheme.success : AppTheme.textSecondary)),
                Switch(value: _enabled, onChanged: _setEnabled, activeColor: AppTheme.success),
              ]),
            ),
            const Spacer(),
            ElevatedButton.icon(onPressed: () => _openForm(), icon: const Icon(Icons.add, size: 18), label: const Text('New Scheme')),
          ]),
        ),
        if (!_enabled)
          Container(
            width: double.infinity,
            color: Colors.orange.withOpacity(0.08),
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
            child: const Text('Schemes are OFF. They will not be suggested on Sales Orders or Invoices until you switch this LIVE. You can still create and edit them here.',
                style: TextStyle(fontSize: 12, color: Colors.deepOrange)),
          ),
        // Filters
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
          child: Row(children: [
            Expanded(child: TextField(
              decoration: const InputDecoration(hintText: 'Search schemes...', prefixIcon: Icon(Icons.search, size: 18), isDense: true, border: OutlineInputBorder()),
              onChanged: (v) => setState(() => _search = v),
            )),
            const SizedBox(width: 12),
            _typeChip('all', 'All'),
            const SizedBox(width: 6),
            _typeChip('foc', 'FOC'),
            const SizedBox(width: 6),
            _typeChip('qty_slab', 'Slab discount'),
          ]),
        ),
        Expanded(
          child: _filtered.isEmpty
              ? Center(child: Text(_schemes.isEmpty ? 'No schemes yet — create your first one.' : 'No schemes match.', style: const TextStyle(color: AppTheme.textSecondary)))
              : ListView.separated(
                  padding: const EdgeInsets.all(20),
                  itemCount: _filtered.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 10),
                  itemBuilder: (_, i) => _schemeCard(_filtered[i]),
                ),
        ),
      ]),
    );
  }

  Widget _typeChip(String value, String label) {
    final active = _typeFilter == value;
    return GestureDetector(
      onTap: () => setState(() => _typeFilter = value),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: active ? AppTheme.primary : Colors.white,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: active ? AppTheme.primary : AppTheme.border),
        ),
        child: Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: active ? Colors.white : AppTheme.textSecondary)),
      ),
    );
  }

  Widget _schemeCard(Map<String, dynamic> s) {
    final type = s['scheme_type'] as String? ?? 'foc';
    final active = s['is_active'] as bool? ?? true;
    final slabs = List<Map<String, dynamic>>.from(s['scheme_slabs'] as List? ?? const []);
    final nProd = (s['scheme_products'] as List? ?? const []).length;
    final nCust = (s['scheme_customers'] as List? ?? const []).length;
    final nBranch = (s['scheme_branches'] as List? ?? const []).length;
    final validFrom = s['valid_from'] as String?;
    final validTo = s['valid_to'] as String?;
    String pName(String? pid) => pid == null ? '' : (_products.firstWhere((p) => p['id'] == pid, orElse: () => const {})['name'] as String? ?? 'product');
    String benefit;
    if (type == 'foc') {
      final buy = _numText(s['foc_buy_qty']);
      final free = _numText(s['foc_free_qty']);
      final fp = s['foc_free_product_id'] as String?;
      final fpName = fp == null ? 'same product' : pName(fp);
      benefit = 'Buy $buy → get $free free ($fpName)${(s['foc_repeat'] as bool? ?? true) ? ', repeating' : ''}'
          '${s['foc_family_total'] == true ? ' · whole family counted together' : ''}'
          '${s['foc_shop_picks'] == true ? ' · shop picks the free pieces (any product of the family)' : ''}';
    } else if (type == 'qty_slab') {
      benefit = slabs.isEmpty
          ? 'No slabs defined'
          : (slabs..sort((a, b) => ((a['min_qty'] as num?) ?? 0).compareTo((b['min_qty'] as num?) ?? 0)))
              .map((sl) => '${_numText(sl['min_qty'])}${sl['max_qty'] == null ? '+' : '–${_numText(sl['max_qty'])}'} = ${_numText(sl['discount_value'])}${sl['discount_type'] == 'percent' ? '%' : '/unit'}')
              .join('   ·   ');
    } else if (type == 'combo') {
      final combo = List<Map<String, dynamic>>.from(s['scheme_combo_items'] as List? ?? const []);
      final need = combo.map((c) => '${_numText(c['min_qty'])}× ${pName(c['product_id'] as String?)}').join(' + ');
      final fp = s['foc_free_product_id'] as String?;
      final rewardParts = <String>[
        if (fp != null) '${_numText(s['foc_free_qty'])}× ${pName(fp)}',
        if (((s['free_text_reward'] as String?)?.trim().isNotEmpty ?? false)) '${s['free_text_reward']} (non-inventory)',
      ];
      benefit = 'Buy $need → free ${rewardParts.join(' + ')}';
    } else if (type == 'invoice_discount') {
      final v = _numText(s['invoice_discount_value']);
      final unit = s['invoice_discount_type'] == 'percent' ? '%' : ' Rs';
      final min = (s['invoice_min_value'] as num?);
      benefit = 'Invoice${min != null && min > 0 ? ' ≥ Rs ${_numText(min)}' : ''} → $v$unit off the whole bill';
    } else { // promo_price
      final promos = List<Map<String, dynamic>>.from(s['scheme_promo_prices'] as List? ?? const []);
      benefit = promos.isEmpty ? 'No promo prices set'
          : promos.map((p) => '${pName(p['product_id'] as String?)} @ Rs ${_numText(p['promo_price'])}').join('   ·   ');
    }
    final pill = {'foc': ['FOC', Colors.teal], 'qty_slab': ['SLAB', Colors.indigo], 'combo': ['COMBO', Colors.deepPurple], 'invoice_discount': ['INVOICE', Colors.blue], 'promo_price': ['PROMO', Colors.orange]}[type] ?? ['FOC', Colors.teal];
    return Opacity(
      opacity: active ? 1 : 0.55,
      child: Container(
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            _pill(pill[0] as String, pill[1] as Color),
            const SizedBox(width: 8),
            Expanded(child: Text(s['name'] as String? ?? '-', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700))),
            _pill(active ? 'ACTIVE' : 'PAUSED', active ? AppTheme.success : AppTheme.textSecondary),
            const SizedBox(width: 8),
            Text('Priority ${s['priority'] ?? 100}', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
          ]),
          if ((s['description'] as String?)?.trim().isNotEmpty ?? false) ...[
            const SizedBox(height: 4),
            Text(s['description'] as String, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
          ],
          const SizedBox(height: 8),
          Text(benefit, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppTheme.primary)),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
            _tag(Icons.inventory_2_outlined, nProd == 0 ? 'All products' : '$nProd product(s)'),
            _tag(Icons.store_outlined, nCust == 0 ? 'All customers' : '$nCust customer(s)'),
            _tag(Icons.apartment_outlined, nBranch == 0 ? 'All branches' : '$nBranch branch(es)'),
            if (validFrom != null || validTo != null)
              _tag(Icons.event_outlined, '${validFrom ?? '…'} → ${validTo ?? '…'}'),
            if (((s['block_aging_days'] as num?)?.toInt() ?? 0) > 0)
              _tag(Icons.hourglass_bottom_outlined, 'Block >${(s['block_aging_days'] as num).toInt()}d dues'),
            if (s['block_over_limit'] == true)
              _tag(Icons.account_balance_wallet_outlined, 'Block over-limit'),
          ]),
          const Divider(height: 20),
          Row(children: [
            TextButton.icon(onPressed: () => _toggleActive(s), icon: Icon(active ? Icons.pause_circle_outline : Icons.play_circle_outline, size: 18), label: Text(active ? 'Pause' : 'Activate')),
            const Spacer(),
            TextButton.icon(onPressed: () => _openForm(s), icon: const Icon(Icons.edit_outlined, size: 18), label: const Text('Edit')),
            TextButton.icon(onPressed: () => _delete(s), icon: const Icon(Icons.delete_outline, size: 18, color: AppTheme.danger), label: const Text('Delete', style: TextStyle(color: AppTheme.danger))),
          ]),
        ]),
      ),
    );
  }

  Widget _pill(String t, Color c) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(color: c.withOpacity(0.12), borderRadius: BorderRadius.circular(4)),
        child: Text(t, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: c)),
      );

  Widget _tag(IconData ic, String t) => Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(ic, size: 14, color: AppTheme.textSecondary),
        const SizedBox(width: 4),
        Text(t, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
      ]);

  static String _numText(Object? v) {
    if (v == null) return '0';
    final n = (v as num).toDouble();
    return n == n.roundToDouble() ? n.toInt().toString() : n.toString();
  }
}

// ─────────────────────────────────────────────────────────────────────────
// Create / edit form
// ─────────────────────────────────────────────────────────────────────────
class _SchemeFormDialog extends StatefulWidget {
  const _SchemeFormDialog({
    required this.orgId,
    required this.scheme,
    required this.products,
    required this.customers,
    required this.branches,
    required this.users,
    required this.createdBy,
    required this.focFlowEnabled,
    required this.onEnableFocFlow,
  });
  final String orgId;
  final Map<String, dynamic>? scheme;
  final List<Map<String, dynamic>> products;
  final List<Map<String, dynamic>> customers;
  final List<Map<String, dynamic>> branches;
  final List<Map<String, dynamic>> users;
  final String? createdBy;
  final bool focFlowEnabled;
  final Future<bool> Function() onEnableFocFlow;

  @override
  State<_SchemeFormDialog> createState() => _SchemeFormDialogState();
}

class _SchemeFormDialogState extends State<_SchemeFormDialog> {
  final _nameCtrl = TextEditingController();
  final _descCtrl = TextEditingController();
  final _priorityCtrl = TextEditingController(text: '100');
  String _type = 'foc';
  bool _active = true;
  DateTime? _validFrom;
  DateTime? _validTo;

  // scope
  bool _allProducts = true;
  bool _allCustomers = true;
  bool _allBranches = true;
  final Set<String> _prodIds = {};
  final Set<String> _custIds = {};
  final Set<String> _branchIds = {};

  // FOC
  final _buyQtyCtrl = TextEditingController();
  final _freeQtyCtrl = TextEditingController();
  String? _freeProductId; // null = same as purchased
  bool _focRepeat = true;
  final _maxFreeCtrl = TextEditingController();
  bool _focFamilyTotal = false; // schemes.foc_family_total — quantities of one spec family add up
  bool _focShopPicks = false; // schemes.foc_shop_picks — salesperson picks free pieces from the spec grid row

  // slabs
  final List<_SlabRow> _slabs = [];

  // combo
  final List<_ComboRow> _comboItems = [];
  final _freeTextCtrl = TextEditingController(); // combo non-inventory reward

  // invoice_discount
  final _invoiceMinCtrl = TextEditingController();
  String _invoiceDiscType = 'percent';
  final _invoiceDiscValueCtrl = TextEditingController();

  // promo_price
  final List<_PromoRow> _promoRows = [];

  bool _saving = false;
  late bool _focFlow; // local mirror of org.foc_enabled

  // Eligibility + override (per scheme)
  int _blockAgingDays = 0; // 0 = no aging check; else 30/60/90/120
  bool _blockOverLimit = false;
  bool _overridable = true;
  bool _exclIncentive = false; // lines using this scheme do not count toward dealer incentive
  final Set<String> _overrideUserIds = {};

  @override
  void initState() {
    super.initState();
    _focFlow = widget.focFlowEnabled;
    final s = widget.scheme;
    if (s != null) {
      _nameCtrl.text = s['name'] as String? ?? '';
      _descCtrl.text = s['description'] as String? ?? '';
      _priorityCtrl.text = '${s['priority'] ?? 100}';
      _type = s['scheme_type'] as String? ?? 'foc';
      _active = s['is_active'] as bool? ?? true;
      _validFrom = s['valid_from'] != null ? DateTime.tryParse(s['valid_from'] as String) : null;
      _validTo = s['valid_to'] != null ? DateTime.tryParse(s['valid_to'] as String) : null;
      _allProducts = s['all_products'] as bool? ?? true;
      _allCustomers = s['all_customers'] as bool? ?? true;
      _allBranches = s['all_branches'] as bool? ?? true;
      for (final r in (s['scheme_products'] as List? ?? const [])) { _prodIds.add(r['product_id'] as String); }
      for (final r in (s['scheme_customers'] as List? ?? const [])) { _custIds.add(r['customer_id'] as String); }
      for (final r in (s['scheme_branches'] as List? ?? const [])) { _branchIds.add(r['branch_id'] as String); }
      _buyQtyCtrl.text = _plain(s['foc_buy_qty']);
      _freeQtyCtrl.text = _plain(s['foc_free_qty']);
      _freeProductId = s['foc_free_product_id'] as String?;
      _focRepeat = s['foc_repeat'] as bool? ?? true;
      _maxFreeCtrl.text = _plain(s['foc_max_free_qty']);
      _focShopPicks = s['foc_shop_picks'] == true;
      _focFamilyTotal = s['foc_family_total'] == true;
      _blockAgingDays = (s['block_aging_days'] as num?)?.toInt() ?? 0;
      _blockOverLimit = s['block_over_limit'] as bool? ?? false;
      _overridable = s['overridable'] as bool? ?? true;
      _exclIncentive = s['excl_incentive'] as bool? ?? false;
      for (final id in ((s['override_user_ids'] as String?) ?? '').split(',').map((x) => x.trim()).where((x) => x.isNotEmpty)) {
        _overrideUserIds.add(id);
      }
      for (final sl in (s['scheme_slabs'] as List? ?? const [])) {
        _slabs.add(_SlabRow(
          min: _plain(sl['min_qty']),
          max: _plain(sl['max_qty']),
          type: sl['discount_type'] as String? ?? 'percent',
          value: _plain(sl['discount_value']),
        ));
      }
      _freeTextCtrl.text = s['free_text_reward'] as String? ?? '';
      _invoiceMinCtrl.text = _plain(s['invoice_min_value']);
      _invoiceDiscType = s['invoice_discount_type'] as String? ?? 'percent';
      _invoiceDiscValueCtrl.text = _plain(s['invoice_discount_value']);
      for (final ci in (s['scheme_combo_items'] as List? ?? const [])) {
        _comboItems.add(_ComboRow(productId: ci['product_id'] as String?, minQty: _plain(ci['min_qty'])));
      }
      for (final pp in (s['scheme_promo_prices'] as List? ?? const [])) {
        _promoRows.add(_PromoRow(productId: pp['product_id'] as String?, price: _plain(pp['promo_price'])));
      }
    }
    if (_slabs.isEmpty) _slabs.add(_SlabRow());
    if (_comboItems.isEmpty) _comboItems.add(_ComboRow());
    if (_promoRows.isEmpty) _promoRows.add(_PromoRow());
  }

  static String _plain(Object? v) {
    if (v == null) return '';
    final n = (v as num).toDouble();
    return n == n.roundToDouble() ? n.toInt().toString() : n.toString();
  }

  @override
  void dispose() {
    _nameCtrl.dispose(); _descCtrl.dispose(); _priorityCtrl.dispose();
    _buyQtyCtrl.dispose(); _freeQtyCtrl.dispose(); _maxFreeCtrl.dispose();
    _freeTextCtrl.dispose(); _invoiceMinCtrl.dispose(); _invoiceDiscValueCtrl.dispose();
    for (final s in _slabs) { s.dispose(); }
    for (final c in _comboItems) { c.dispose(); }
    for (final p in _promoRows) { p.dispose(); }
    super.dispose();
  }

  void _snack(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating));
  }

  Future<void> _pickDate(bool from) async {
    final init = (from ? _validFrom : _validTo) ?? DateTime.now();
    final d = await showDatePicker(context: context, initialDate: init, firstDate: DateTime(2020), lastDate: DateTime(2100));
    if (d == null) return;
    setState(() { if (from) { _validFrom = d; } else { _validTo = d; } });
  }

  Future<void> _pickMulti({required String title, required List<Map<String, dynamic>> items, required Set<String> selected, required String Function(Map<String, dynamic>) label}) async {
    final tmp = Set<String>.from(selected);
    String q = '';
    final result = await showDialog<bool>(context: context, builder: (ctx) {
      return StatefulBuilder(builder: (ctx, setLocal) {
        final filtered = items.where((it) => q.isEmpty || label(it).toLowerCase().contains(q.toLowerCase())).take(400).toList();
        return AlertDialog(
          title: Text(title),
          content: SizedBox(width: 420, height: 460, child: Column(children: [
            TextField(
              decoration: const InputDecoration(hintText: 'Search...', prefixIcon: Icon(Icons.search, size: 18), isDense: true),
              onChanged: (v) => setLocal(() => q = v),
            ),
            Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: Row(children: [
              Text('${tmp.length} selected', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
              const Spacer(),
              TextButton(onPressed: () => setLocal(() => tmp.clear()), child: const Text('Clear all')),
            ])),
            Expanded(child: ListView.builder(itemCount: filtered.length, itemBuilder: (_, i) {
              final it = filtered[i];
              final id = it['id'] as String;
              final on = tmp.contains(id);
              return CheckboxListTile(
                dense: true,
                value: on,
                title: Text(label(it), style: const TextStyle(fontSize: 13)),
                onChanged: (v) => setLocal(() { if (v == true) { tmp.add(id); } else { tmp.remove(id); } }),
              );
            })),
          ])),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Done')),
          ],
        );
      });
    });
    if (result == true) setState(() { selected..clear()..addAll(tmp); });
  }

  Future<void> _save() async {
    // Validate
    if (_nameCtrl.text.trim().isEmpty) { _snack('Give the scheme a name'); return; }
    final priority = int.tryParse(_priorityCtrl.text.trim()) ?? 100;
    if (_type == 'foc') {
      final buy = double.tryParse(_buyQtyCtrl.text.trim()) ?? 0;
      final free = double.tryParse(_freeQtyCtrl.text.trim()) ?? 0;
      if (buy <= 0 || free <= 0) { _snack('FOC needs a buy quantity and a free quantity greater than 0'); return; }
    } else if (_type == 'qty_slab') {
      final valid = _slabs.where((s) => s.isFilled).toList();
      if (valid.isEmpty) { _snack('Add at least one quantity slab'); return; }
      for (final s in valid) {
        if ((double.tryParse(s.value.text.trim()) ?? 0) <= 0) { _snack('Each slab needs a discount value greater than 0'); return; }
      }
    } else if (_type == 'combo') {
      if (_comboItems.where((c) => c.isFilled).isEmpty) { _snack('Add at least one required product for the combo'); return; }
      final hasInv = _freeProductId != null && (double.tryParse(_freeQtyCtrl.text.trim()) ?? 0) > 0;
      final hasText = _freeTextCtrl.text.trim().isNotEmpty;
      if (!hasInv && !hasText) { _snack('Set a reward: a free inventory item (with qty) and/or a free-text reward'); return; }
    } else if (_type == 'invoice_discount') {
      if ((double.tryParse(_invoiceDiscValueCtrl.text.trim()) ?? 0) <= 0) { _snack('Enter a discount value greater than 0'); return; }
    } else if (_type == 'promo_price') {
      if (_promoRows.where((p) => p.isFilled).isEmpty) { _snack('Add at least one product with a promo price'); return; }
    }
    if (!_allProducts && _prodIds.isEmpty) { _snack('Pick at least one product, or switch to All products'); return; }
    if (!_allCustomers && _custIds.isEmpty) { _snack('Pick at least one customer, or switch to All customers'); return; }
    if (!_allBranches && _branchIds.isEmpty) { _snack('Pick at least one branch, or switch to All branches'); return; }

    // A Buy-X-Get-Y scheme puts free units in the FOC section — which is only
    // visible when the FOC products flow is on. Offer to enable it now.
    if ((_type == 'foc' || (_type == 'combo' && _freeProductId != null)) && !_focFlow) {
      final choice = await showDialog<String>(context: context, builder: (ctx) => AlertDialog(
        title: const Text('Enable FOC section?'),
        content: const Text('This scheme adds a free inventory item to the FOC section of the Sales Order, which is currently OFF for this org — the free goods would not appear there.\n\nEnable the FOC products flow so they show up?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, 'cancel'), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, 'skip'), child: const Text('Save without it')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, 'enable'), child: const Text('Enable & save')),
        ],
      ));
      if (choice == null || choice == 'cancel') return;
      if (choice == 'enable') {
        final ok = await widget.onEnableFocFlow();
        if (ok && mounted) setState(() => _focFlow = true);
      }
    }

    setState(() => _saving = true);
    final client = Supabase.instance.client;
    final isEdit = widget.scheme != null;
    final id = isEdit ? widget.scheme!['id'] as String : 'schm_${DateTime.now().millisecondsSinceEpoch}';
    final now = DateTime.now().toUtc().toIso8601String();
    final fmt = DateFormat('yyyy-MM-dd');
    try {
      final header = {
        'id': id,
        'org_id': widget.orgId,
        'name': _nameCtrl.text.trim(),
        'description': _descCtrl.text.trim().isEmpty ? null : _descCtrl.text.trim(),
        'scheme_type': _type,
        'is_active': _active,
        'priority': priority,
        'valid_from': _validFrom != null ? fmt.format(_validFrom!) : null,
        'valid_to': _validTo != null ? fmt.format(_validTo!) : null,
        'all_products': _allProducts,
        'all_customers': _allCustomers,
        'all_branches': _allBranches,
        'foc_buy_qty': _type == 'foc' ? double.tryParse(_buyQtyCtrl.text.trim()) : null,
        'foc_free_qty': (_type == 'foc' || _type == 'combo') ? double.tryParse(_freeQtyCtrl.text.trim()) : null,
        'foc_free_product_id': (_type == 'foc' || _type == 'combo') ? _freeProductId : null,
        'foc_repeat': _focRepeat,
        'foc_max_free_qty': _type == 'foc' && _maxFreeCtrl.text.trim().isNotEmpty ? double.tryParse(_maxFreeCtrl.text.trim()) : null,
        // Sent only when ticked or already stored, so offers still save on a
        // database that has not had the field-ordering update yet.
        if ((_type == 'foc' && _focFamilyTotal) || (widget.scheme?.containsKey('foc_family_total') ?? false))
          'foc_family_total': _type == 'foc' && _focFamilyTotal,
        if ((_type == 'foc' && _focShopPicks) || (widget.scheme?.containsKey('foc_shop_picks') ?? false))
          'foc_shop_picks': _type == 'foc' && _focShopPicks,
        'free_text_reward': _type == 'combo' && _freeTextCtrl.text.trim().isNotEmpty ? _freeTextCtrl.text.trim() : null,
        'invoice_min_value': _type == 'invoice_discount' && _invoiceMinCtrl.text.trim().isNotEmpty ? double.tryParse(_invoiceMinCtrl.text.trim()) : null,
        'invoice_discount_type': _type == 'invoice_discount' ? _invoiceDiscType : null,
        'invoice_discount_value': _type == 'invoice_discount' ? double.tryParse(_invoiceDiscValueCtrl.text.trim()) : null,
        'block_aging_days': _blockAgingDays == 0 ? null : _blockAgingDays,
        'block_over_limit': _blockOverLimit,
        'overridable': _overridable,
        'excl_incentive': _exclIncentive,
        'override_user_ids': _overrideUserIds.isEmpty ? null : _overrideUserIds.join(','),
        'updated_at': now,
        if (!isEdit) 'created_by': widget.createdBy,
      };
      if (isEdit) {
        await client.from('schemes').update(header).eq('id', id);
      } else {
        await client.from('schemes').insert(header);
      }

      // Replace children (delete then insert).
      await client.from('scheme_slabs').delete().eq('scheme_id', id);
      await client.from('scheme_products').delete().eq('scheme_id', id);
      await client.from('scheme_customers').delete().eq('scheme_id', id);
      await client.from('scheme_branches').delete().eq('scheme_id', id);
      await client.from('scheme_combo_items').delete().eq('scheme_id', id);
      await client.from('scheme_promo_prices').delete().eq('scheme_id', id);

      if (_type == 'qty_slab') {
        final rows = _slabs.where((s) => s.isFilled).map((s) => {
              'id': 'slab_${DateTime.now().microsecondsSinceEpoch}_${_slabs.indexOf(s)}',
              'org_id': widget.orgId,
              'scheme_id': id,
              'min_qty': double.tryParse(s.min.text.trim()) ?? 0,
              'max_qty': s.max.text.trim().isEmpty ? null : double.tryParse(s.max.text.trim()),
              'discount_type': s.type,
              'discount_value': double.tryParse(s.value.text.trim()) ?? 0,
            }).toList();
        if (rows.isNotEmpty) await client.from('scheme_slabs').insert(rows);
      }
      if (_type == 'combo') {
        final rows = _comboItems.where((c) => c.isFilled).map((c) => {
              'org_id': widget.orgId, 'scheme_id': id, 'product_id': c.productId,
              'min_qty': double.tryParse(c.min.text.trim()) ?? 1,
            }).toList();
        if (rows.isNotEmpty) await client.from('scheme_combo_items').insert(rows);
      }
      if (_type == 'promo_price') {
        final rows = _promoRows.where((p) => p.isFilled).map((p) => {
              'org_id': widget.orgId, 'scheme_id': id, 'product_id': p.productId,
              'promo_price': double.tryParse(p.price.text.trim()) ?? 0,
            }).toList();
        if (rows.isNotEmpty) await client.from('scheme_promo_prices').insert(rows);
      }
      if (!_allProducts && _prodIds.isNotEmpty) {
        await client.from('scheme_products').insert(_prodIds.map((p) => {'org_id': widget.orgId, 'scheme_id': id, 'product_id': p}).toList());
      }
      if (!_allCustomers && _custIds.isNotEmpty) {
        await client.from('scheme_customers').insert(_custIds.map((c) => {'org_id': widget.orgId, 'scheme_id': id, 'customer_id': c}).toList());
      }
      if (!_allBranches && _branchIds.isNotEmpty) {
        await client.from('scheme_branches').insert(_branchIds.map((b) => {'org_id': widget.orgId, 'scheme_id': id, 'branch_id': b}).toList());
      }
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) setState(() => _saving = false);
      _snack(e is PostgrestException
          ? 'Could not save the scheme: ${e.message}${(e.code ?? '').isEmpty ? '' : ' (${e.code})'}'
          : friendlyError('Could not save the scheme', e));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720, maxHeight: 720),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          // Title bar
          Container(
            padding: const EdgeInsets.fromLTRB(20, 16, 12, 16),
            decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border))),
            child: Row(children: [
              const Icon(Icons.local_offer_outlined, color: AppTheme.primary),
              const SizedBox(width: 10),
              Text(widget.scheme == null ? 'New Scheme' : 'Edit Scheme', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
              const Spacer(),
              IconButton(onPressed: _saving ? null : () => Navigator.pop(context, false), icon: const Icon(Icons.close)),
            ]),
          ),
          Expanded(child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              // Name + priority
              Row(children: [
                Expanded(flex: 3, child: TextField(controller: _nameCtrl, decoration: const InputDecoration(labelText: 'Scheme name *', isDense: true, border: OutlineInputBorder()))),
                const SizedBox(width: 12),
                Expanded(child: TextField(controller: _priorityCtrl, keyboardType: TextInputType.number, inputFormatters: [FilteringTextInputFormatter.digitsOnly], decoration: const InputDecoration(labelText: 'Priority', helperText: 'lower first', isDense: true, border: OutlineInputBorder()))),
                const SizedBox(width: 12),
                Column(children: [
                  const Text('Active', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                  Switch(value: _active, onChanged: (v) => setState(() => _active = v), activeColor: AppTheme.success),
                ]),
              ]),
              const SizedBox(height: 12),
              TextField(controller: _descCtrl, maxLines: 2, decoration: const InputDecoration(labelText: 'Description (optional)', isDense: true, border: OutlineInputBorder())),
              const SizedBox(height: 16),
              // Type
              const Text('Scheme type', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
              const SizedBox(height: 6),
              Wrap(spacing: 8, runSpacing: 8, children: [
                _typeOption('foc', 'Buy X get Y free', Icons.redeem_outlined),
                _typeOption('qty_slab', 'Quantity-slab discount', Icons.percent_outlined),
                _typeOption('combo', 'Combo / bundle', Icons.category_outlined),
                _typeOption('invoice_discount', 'Whole-invoice discount', Icons.receipt_long_outlined),
                _typeOption('promo_price', 'Special promo price', Icons.sell_outlined),
              ]),
              const SizedBox(height: 16),
              if (_type == 'foc') _focSection()
              else if (_type == 'qty_slab') _slabSection()
              else if (_type == 'combo') _comboSection()
              else if (_type == 'invoice_discount') _invoiceDiscountSection()
              else _promoPriceSection(),
              const SizedBox(height: 16),
              const Divider(),
              const SizedBox(height: 8),
              // Validity
              const Text('Validity (optional)', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
              const SizedBox(height: 6),
              Row(children: [
                Expanded(child: _dateField('From', _validFrom, () => _pickDate(true), () => setState(() => _validFrom = null))),
                const SizedBox(width: 12),
                Expanded(child: _dateField('To', _validTo, () => _pickDate(false), () => setState(() => _validTo = null))),
              ]),
              const SizedBox(height: 16),
              // Scope
              const Text('Who / where it applies', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
              const SizedBox(height: 6),
              _scopeRow(
                label: 'Products',
                all: _allProducts,
                count: _prodIds.length,
                onAll: (v) => setState(() => _allProducts = v),
                onPick: () => _pickMulti(title: 'Products in this scheme', items: widget.products, selected: _prodIds, label: (p) => '${p['name']}${p['sku'] != null ? '  ·  ${p['sku']}' : ''}'),
                hint: _type == 'foc' ? 'the products that trigger the free goods' : 'the products the discount applies to',
              ),
              _scopeRow(
                label: 'Customers',
                all: _allCustomers,
                count: _custIds.length,
                onAll: (v) => setState(() => _allCustomers = v),
                onPick: () => _pickMulti(title: 'Customers eligible', items: widget.customers, selected: _custIds, label: (c) => '${c['shop_name']}${c['code'] != null ? '  ·  ${c['code']}' : ''}'),
                hint: 'leave as All to offer it to everyone',
              ),
              _scopeRow(
                label: 'Branches',
                all: _allBranches,
                count: _branchIds.length,
                onAll: (v) => setState(() => _allBranches = v),
                onPick: () => _pickMulti(title: 'Branches', items: widget.branches, selected: _branchIds, label: (b) => b['name'] as String? ?? '-'),
                hint: 'restrict to specific branches if needed',
              ),
              const SizedBox(height: 16),
              const Divider(),
              const SizedBox(height: 8),
              const Text('Customer eligibility (optional)', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
              const SizedBox(height: 8),
              Row(children: [
                Expanded(child: DropdownButtonFormField<int>(
                  value: _blockAgingDays,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Block if customer has dues older than', isDense: true, border: OutlineInputBorder()),
                  items: const [
                    DropdownMenuItem(value: 0, child: Text('No aging check', style: TextStyle(fontSize: 13))),
                    DropdownMenuItem(value: 30, child: Text('30 days', style: TextStyle(fontSize: 13))),
                    DropdownMenuItem(value: 60, child: Text('60 days', style: TextStyle(fontSize: 13))),
                    DropdownMenuItem(value: 90, child: Text('90 days', style: TextStyle(fontSize: 13))),
                    DropdownMenuItem(value: 120, child: Text('120 days', style: TextStyle(fontSize: 13))),
                  ],
                  onChanged: (v) => setState(() => _blockAgingDays = v ?? 0),
                )),
              ]),
              const SizedBox(height: 8),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                value: _blockOverLimit,
                onChanged: (v) => setState(() => _blockOverLimit = v ?? false),
                title: const Text('Block if customer is over their credit limit', style: TextStyle(fontSize: 13)),
                controlAffinity: ListTileControlAffinity.leading,
              ),
              const SizedBox(height: 4),
              Container(
                margin: const EdgeInsets.symmetric(vertical: 6),
                padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
                decoration: BoxDecoration(
                  color: _exclIncentive ? const Color(0xFFE6EEFF) : Colors.transparent,
                  border: Border.all(color: _exclIncentive ? AppTheme.primary : AppTheme.border),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: _exclIncentive,
                  onChanged: (v) => setState(() => _exclIncentive = v),
                  title: const Text('Dealer incentive: not counted on lines using this scheme', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                  subtitle: const Text('The offer is the benefit, so the lines it applies to leave the dealer incentive. Other lines on the same order still count.', style: TextStyle(fontSize: 11)),
                ),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                value: _overridable,
                onChanged: (v) => setState(() => _overridable = v),
                title: const Text('Allow override when not eligible', style: TextStyle(fontSize: 13)),
                subtitle: const Text('If off, an ineligible customer is hard-blocked for everyone.', style: TextStyle(fontSize: 11)),
              ),
              if (_overridable) Padding(
                padding: const EdgeInsets.only(left: 4, top: 4),
                child: Row(children: [
                  const Expanded(child: Text('Who can override (admins always can):', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
                  ChoiceChip(
                    label: Text(_overrideUserIds.isEmpty ? 'Admins only' : '${_overrideUserIds.length} + admins', style: const TextStyle(fontSize: 12)),
                    selected: _overrideUserIds.isNotEmpty,
                    onSelected: (_) => _pickMulti(title: 'Users who may override', items: widget.users, selected: _overrideUserIds, label: (u) => '${u['name'] ?? u['email'] ?? '-'}${u['email'] != null ? '  ·  ${u['email']}' : ''}'),
                  ),
                  const SizedBox(width: 8),
                  TextButton(onPressed: () => _pickMulti(title: 'Users who may override', items: widget.users, selected: _overrideUserIds, label: (u) => '${u['name'] ?? u['email'] ?? '-'}${u['email'] != null ? '  ·  ${u['email']}' : ''}'), child: const Text('Choose', style: TextStyle(fontSize: 12))),
                ]),
              ),
            ]),
          )),
          // Footer
          Container(
            padding: const EdgeInsets.all(14),
            decoration: const BoxDecoration(border: Border(top: BorderSide(color: AppTheme.border))),
            child: Row(children: [
              const Spacer(),
              TextButton(onPressed: _saving ? null : () => Navigator.pop(context, false), child: const Text('Cancel')),
              const SizedBox(width: 8),
              ElevatedButton.icon(
                onPressed: _saving ? null : _save,
                icon: _saving ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)) : const Icon(Icons.check, size: 18),
                label: Text(_saving ? 'Saving...' : 'Save scheme'),
              ),
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _typeOption(String value, String label, IconData ic) {
    final active = _type == value;
    return SizedBox(width: 210, child: GestureDetector(
      onTap: () => setState(() => _type = value),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        decoration: BoxDecoration(
          color: active ? AppTheme.primary.withOpacity(0.08) : Colors.white,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: active ? AppTheme.primary : AppTheme.border, width: active ? 1.5 : 1),
        ),
        child: Row(children: [
          Icon(ic, size: 18, color: active ? AppTheme.primary : AppTheme.textSecondary),
          const SizedBox(width: 8),
          Expanded(child: Text(label, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: active ? AppTheme.primary : Colors.black87))),
          if (active) const Icon(Icons.check_circle, size: 16, color: AppTheme.primary),
        ]),
      ),
    ));
  }

  Widget _focSection() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: Colors.teal.withOpacity(0.04), borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.teal.withOpacity(0.2))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: TextField(controller: _buyQtyCtrl, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'Buy quantity (X) *', isDense: true, border: OutlineInputBorder()))),
          const Padding(padding: EdgeInsets.symmetric(horizontal: 10), child: Text('→', style: TextStyle(fontSize: 18))),
          Expanded(child: TextField(controller: _freeQtyCtrl, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'Free quantity (Y) *', isDense: true, border: OutlineInputBorder()))),
        ]),
        const SizedBox(height: 12),
        DropdownButtonFormField<String?>(
          value: _freeProductId,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Free product', isDense: true, border: OutlineInputBorder()),
          items: [
            const DropdownMenuItem<String?>(value: null, child: Text('Same as the purchased product', style: TextStyle(fontSize: 13))),
            ...widget.products.map((p) => DropdownMenuItem<String?>(value: p['id'] as String, child: Text('${p['name']}', style: const TextStyle(fontSize: 13), overflow: TextOverflow.ellipsis))),
          ],
          onChanged: (v) => setState(() => _freeProductId = v),
        ),
        const SizedBox(height: 12),
        Row(children: [
          Expanded(child: SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            value: _focRepeat,
            onChanged: (v) => setState(() => _focRepeat = v),
            title: const Text('Repeat per multiple', style: TextStyle(fontSize: 13)),
            subtitle: const Text('e.g. buy 10 get 1 → 25 gives 2 free', style: TextStyle(fontSize: 11)),
          )),
          const SizedBox(width: 12),
          Expanded(child: TextField(controller: _maxFreeCtrl, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'Max free / line', helperText: 'blank = no cap', isDense: true, border: OutlineInputBorder()))),
        ]),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          controlAffinity: ListTileControlAffinity.leading,
          value: _focFamilyTotal,
          onChanged: (v) => setState(() => _focFamilyTotal = v ?? false),
          title: const Text('Count the whole spec family together', style: TextStyle(fontSize: 13)),
          subtitle: const Text('Pieces of different products in one spec grid family add up towards the buy quantity (e.g. 250 of one colour + 50 of another = 300).', style: TextStyle(fontSize: 11)),
        ),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          controlAffinity: ListTileControlAffinity.leading,
          value: _focShopPicks,
          onChanged: (v) => setState(() => _focShopPicks = v ?? false),
          title: const Text('The shop picks the free pieces (any product of the same spec grid family)', style: TextStyle(fontSize: 13)),
          subtitle: const Text('The salesperson picks them in the app when "Salesperson picks free pieces" is on in Admin Settings → Field ordering.', style: TextStyle(fontSize: 11)),
        ),
        const SizedBox(height: 6),
        const Text('FOC schemes are suggested on the Sales Order (free goods are added as FOC lines and flow to the invoice).', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
        if (!_focFlow) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: Colors.orange.withOpacity(0.10), borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.orange.withOpacity(0.4))),
            child: Row(children: [
              const Icon(Icons.warning_amber_rounded, size: 18, color: Colors.deepOrange),
              const SizedBox(width: 8),
              const Expanded(child: Text('The FOC section is currently OFF on Sales Orders, so free units would not be shown. Enable the FOC products flow to place them there.', style: TextStyle(fontSize: 11.5, color: Colors.deepOrange))),
              const SizedBox(width: 8),
              ElevatedButton(
                onPressed: () async { final ok = await widget.onEnableFocFlow(); if (ok && mounted) setState(() => _focFlow = true); },
                style: ElevatedButton.styleFrom(backgroundColor: Colors.deepOrange, visualDensity: VisualDensity.compact),
                child: const Text('Enable FOC', style: TextStyle(fontSize: 12)),
              ),
            ]),
          ),
        ],
      ]),
    );
  }

  Widget _slabSection() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: Colors.indigo.withOpacity(0.04), borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.indigo.withOpacity(0.2))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: const [
          Expanded(flex: 3, child: Text('Min qty', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.textSecondary))),
          SizedBox(width: 8),
          Expanded(flex: 3, child: Text('Max qty (blank = & above)', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.textSecondary))),
          SizedBox(width: 8),
          Expanded(flex: 3, child: Text('Discount', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.textSecondary))),
          SizedBox(width: 40),
        ]),
        const SizedBox(height: 6),
        ..._slabs.asMap().entries.map((e) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(children: [
            Expanded(flex: 3, child: TextField(controller: e.value.min, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), hintText: 'e.g. 5'))),
            const SizedBox(width: 8),
            Expanded(flex: 3, child: TextField(controller: e.value.max, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), hintText: 'e.g. 19'))),
            const SizedBox(width: 8),
            Expanded(flex: 2, child: TextField(controller: e.value.value, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), hintText: 'value'))),
            const SizedBox(width: 4),
            Expanded(flex: 1, child: DropdownButtonFormField<String>(
              value: e.value.type,
              isDense: true,
              decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), contentPadding: EdgeInsets.symmetric(horizontal: 6, vertical: 12)),
              items: const [
                DropdownMenuItem(value: 'percent', child: Text('%', style: TextStyle(fontSize: 13))),
                DropdownMenuItem(value: 'amount', child: Text('Rs', style: TextStyle(fontSize: 13))),
              ],
              onChanged: (v) => setState(() => e.value.type = v ?? 'percent'),
            )),
            IconButton(
              icon: const Icon(Icons.remove_circle_outline, size: 20, color: AppTheme.danger),
              onPressed: _slabs.length == 1 ? null : () => setState(() { _slabs.removeAt(e.key).dispose(); }),
            ),
          ]),
        )),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(onPressed: () => setState(() => _slabs.add(_SlabRow())), icon: const Icon(Icons.add, size: 18), label: const Text('Add slab')),
        ),
        const Text('% is a percent off the line. Rs is a per-unit amount off. Slab discounts are suggested on the Sales Invoice (where prices are set).', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
      ]),
    );
  }

  Widget _comboSection() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: Colors.deepPurple.withOpacity(0.04), borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.deepPurple.withOpacity(0.2))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Required products (all must be on the order, each at its min qty)', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
        const SizedBox(height: 6),
        ..._comboItems.asMap().entries.map((e) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(children: [
            Expanded(flex: 5, child: DropdownButtonFormField<String>(
              value: e.value.productId,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Product', isDense: true, border: OutlineInputBorder()),
              items: widget.products.map((p) => DropdownMenuItem<String>(value: p['id'] as String, child: Text('${p['name']}', style: const TextStyle(fontSize: 13), overflow: TextOverflow.ellipsis))).toList(),
              onChanged: (v) => setState(() => e.value.productId = v),
            )),
            const SizedBox(width: 8),
            Expanded(flex: 2, child: TextField(controller: e.value.min, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'Min qty', isDense: true, border: OutlineInputBorder()))),
            IconButton(icon: const Icon(Icons.remove_circle_outline, size: 20, color: AppTheme.danger), onPressed: _comboItems.length == 1 ? null : () => setState(() => _comboItems.removeAt(e.key).dispose())),
          ]),
        )),
        Align(alignment: Alignment.centerLeft, child: TextButton.icon(onPressed: () => setState(() => _comboItems.add(_ComboRow())), icon: const Icon(Icons.add, size: 18), label: const Text('Add product'))),
        const Divider(height: 20),
        const Text('Reward', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
        const SizedBox(height: 6),
        Row(children: [
          Expanded(flex: 3, child: DropdownButtonFormField<String?>(
            value: _freeProductId,
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Free inventory item (optional)', isDense: true, border: OutlineInputBorder()),
            items: [
              const DropdownMenuItem<String?>(value: null, child: Text('— none —', style: TextStyle(fontSize: 13))),
              ...widget.products.map((p) => DropdownMenuItem<String?>(value: p['id'] as String, child: Text('${p['name']}', style: const TextStyle(fontSize: 13), overflow: TextOverflow.ellipsis))),
            ],
            onChanged: (v) => setState(() => _freeProductId = v),
          )),
          const SizedBox(width: 8),
          Expanded(flex: 1, child: TextField(controller: _freeQtyCtrl, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'Qty', isDense: true, border: OutlineInputBorder()))),
        ]),
        const SizedBox(height: 8),
        TextField(controller: _freeTextCtrl, decoration: const InputDecoration(labelText: 'Or free non-inventory reward (free text)', hintText: 'e.g. Branded umbrella', isDense: true, border: OutlineInputBorder())),
        const SizedBox(height: 6),
        const Text('The inventory free item is added as an FOC line on the Sales Order. A non-inventory reward is recorded and shown on the voucher (it does not affect stock). Set one or both.', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
      ]),
    );
  }

  Widget _invoiceDiscountSection() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: Colors.blue.withOpacity(0.04), borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.blue.withOpacity(0.2))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(flex: 2, child: TextField(controller: _invoiceMinCtrl, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'Invoice value at least (Rs)', helperText: 'blank/0 = any value', isDense: true, border: OutlineInputBorder()))),
          const SizedBox(width: 10),
          Expanded(flex: 2, child: TextField(controller: _invoiceDiscValueCtrl, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'Discount', isDense: true, border: OutlineInputBorder()))),
          const SizedBox(width: 6),
          SizedBox(width: 90, child: DropdownButtonFormField<String>(
            value: _invoiceDiscType,
            isDense: true,
            decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 14)),
            items: const [
              DropdownMenuItem(value: 'percent', child: Text('%', style: TextStyle(fontSize: 13))),
              DropdownMenuItem(value: 'amount', child: Text('Rs', style: TextStyle(fontSize: 13))),
            ],
            onChanged: (v) => setState(() => _invoiceDiscType = v ?? 'percent'),
          )),
        ]),
        const SizedBox(height: 6),
        const Text('When the invoice subtotal reaches the threshold, this % or flat amount comes off the whole bill (spread across the lines). Suggested on the Sales Invoice.', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
      ]),
    );
  }

  Widget _promoPriceSection() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: Colors.orange.withOpacity(0.04), borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.orange.withOpacity(0.2))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Promo unit prices', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
        const SizedBox(height: 6),
        ..._promoRows.asMap().entries.map((e) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(children: [
            Expanded(flex: 5, child: DropdownButtonFormField<String>(
              value: e.value.productId,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Product', isDense: true, border: OutlineInputBorder()),
              items: widget.products.map((p) => DropdownMenuItem<String>(value: p['id'] as String, child: Text('${p['name']}', style: const TextStyle(fontSize: 13), overflow: TextOverflow.ellipsis))).toList(),
              onChanged: (v) => setState(() => e.value.productId = v),
            )),
            const SizedBox(width: 8),
            Expanded(flex: 2, child: TextField(controller: e.value.price, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'Promo price', isDense: true, border: OutlineInputBorder()))),
            IconButton(icon: const Icon(Icons.remove_circle_outline, size: 20, color: AppTheme.danger), onPressed: _promoRows.length == 1 ? null : () => setState(() => _promoRows.removeAt(e.key).dispose())),
          ]),
        )),
        Align(alignment: Alignment.centerLeft, child: TextButton.icon(onPressed: () => setState(() => _promoRows.add(_PromoRow())), icon: const Icon(Icons.add, size: 18), label: const Text('Add product'))),
        const Text('On the Sales Invoice, applying this sets the unit price of these products to the promo price (only when it is lower than the current price).', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
      ]),
    );
  }

  Widget _dateField(String label, DateTime? value, VoidCallback onPick, VoidCallback onClear) {
    return InkWell(
      onTap: onPick,
      child: InputDecorator(
        decoration: InputDecoration(labelText: label, isDense: true, border: const OutlineInputBorder(), suffixIcon: value == null ? const Icon(Icons.event, size: 18) : IconButton(icon: const Icon(Icons.clear, size: 16), onPressed: onClear)),
        child: Text(value == null ? 'Any' : DateFormat('d MMM yyyy').format(value), style: const TextStyle(fontSize: 13)),
      ),
    );
  }

  Widget _scopeRow({required String label, required bool all, required int count, required ValueChanged<bool> onAll, required VoidCallback onPick, required String hint}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(children: [
        SizedBox(width: 92, child: Text(label, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600))),
        const SizedBox(width: 8),
        ChoiceChip(label: const Text('All', style: TextStyle(fontSize: 12)), selected: all, onSelected: (_) => onAll(true)),
        const SizedBox(width: 6),
        ChoiceChip(label: Text(all ? 'Specific' : '$count selected', style: const TextStyle(fontSize: 12)), selected: !all, onSelected: (_) { onAll(false); onPick(); }),
        const SizedBox(width: 10),
        if (!all)
          TextButton(onPressed: onPick, child: const Text('Choose', style: TextStyle(fontSize: 12)))
        else
          Expanded(child: Text(hint, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary), overflow: TextOverflow.ellipsis)),
      ]),
    );
  }
}

class _SlabRow {
  _SlabRow({String? min, String? max, String? type, String? value})
      : min = TextEditingController(text: min ?? ''),
        max = TextEditingController(text: max ?? ''),
        value = TextEditingController(text: value ?? ''),
        type = (type == null || type.isEmpty) ? 'percent' : type;
  final TextEditingController min;
  final TextEditingController max;
  final TextEditingController value;
  String type;
  bool get isFilled => min.text.trim().isNotEmpty && value.text.trim().isNotEmpty;
  void dispose() { min.dispose(); max.dispose(); value.dispose(); }
}

class _ComboRow {
  _ComboRow({this.productId, String? minQty})
      : min = TextEditingController(text: (minQty == null || minQty.isEmpty) ? '1' : minQty);
  String? productId;
  final TextEditingController min;
  bool get isFilled => productId != null && productId!.isNotEmpty;
  void dispose() { min.dispose(); }
}

class _PromoRow {
  _PromoRow({this.productId, String? price})
      : price = TextEditingController(text: price ?? '');
  String? productId;
  final TextEditingController price;
  bool get isFilled => productId != null && productId!.isNotEmpty && price.text.trim().isNotEmpty;
  void dispose() { price.dispose(); }
}
