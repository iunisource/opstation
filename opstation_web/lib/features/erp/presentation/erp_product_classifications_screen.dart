import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/storage/catalog_image_uploader.dart';
import '../../auth/auth_controller.dart';
import '../../../core/utils/friendly_error.dart';

const _taxonomyTypes = {
  'product_type': 'Product Type',
  'main_group': 'Main Group',
  'group': 'Group',
  'sub_group': 'Sub Group',
  'class': 'Class',
  'movement_category': 'Movement Category',
  'pack_unit': 'Master Pack Unit',
};

class ErpProductClassificationsScreen extends ConsumerStatefulWidget {
  const ErpProductClassificationsScreen({super.key});
  @override
  ConsumerState<ErpProductClassificationsScreen> createState() =>
      _ErpProductClassificationsScreenState();
}

class _ErpProductClassificationsScreenState
    extends ConsumerState<ErpProductClassificationsScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabCtrl;
  final Map<String, List<Map<String, dynamic>>> _data = {};
  List<Map<String, dynamic>> _uoms = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    // taxonomy tabs + one Units of Measure tab
    _tabCtrl = TabController(length: _taxonomyTypes.length + 1, vsync: this);
    _load();
  }

  @override
  void dispose() {
    _tabCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) return;
    final client = Supabase.instance.client;
    try {
      final res = await client
          .from('product_taxonomies')
          .select()
          .eq('org_id', orgId)
          .order('name');
      final grouped = <String, List<Map<String, dynamic>>>{};
      for (final type in _taxonomyTypes.keys) {
        grouped[type] = (res as List)
            .where((r) => r['taxonomy_type'] == type)
            .map((r) => Map<String, dynamic>.from(r))
            .toList();
      }
      // UOMs live in their own table; load best-effort so the taxonomy tabs
      // still render even if this fails.
      List<Map<String, dynamic>> uoms = [];
      try {
        final ures = await client
            .from('uoms')
            .select()
            .eq('org_id', orgId)
            .order('name');
        uoms = List<Map<String, dynamic>>.from(ures);
      } catch (_) {}
      setState(() {
        _data
          ..clear()
          ..addAll(grouped);
        _uoms = uoms;
        _loading = false;
      });
    } catch (_) {
      setState(() => _loading = false);
    }
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating));
  }

  // ─────────────────────────── Taxonomy CRUD ───────────────────────────
  void _showDialog(String taxonomyType, Map<String, dynamic>? item) {
    final nameCtrl = TextEditingController(text: item?['name'] ?? '');
    final label = _taxonomyTypes[taxonomyType] ?? taxonomyType;
    final isMov = taxonomyType == 'movement_category';
    final minCtrl = TextEditingController(text: item?['auto_min_days']?.toString() ?? '');
    final winCtrl = TextEditingController(text: item?['auto_window_days']?.toString() ?? '');
    var auto = item?['auto_min_days'] != null;
    showDialog(
      context: context,
      builder: (_) => StatefulBuilder(builder: (dctx, setD) => AlertDialog(
        title: Text(item == null ? 'Add $label' : 'Edit $label'),
        content: SizedBox(
          width: 380,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            TextField(
              controller: nameCtrl,
              decoration: InputDecoration(labelText: '$label Name *'),
              autofocus: true,
            ),
            if (isMov) ...[
              const SizedBox(height: 12),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: auto,
                onChanged: (v) => setD(() => auto = v),
                title: const Text('Assign automatically from sales', style: TextStyle(fontWeight: FontWeight.w700)),
                subtitle: Text(auto ? 'The system sets this category on products based on how often they sell.' : 'Manual: you pick this category on each product yourself.',
                    style: const TextStyle(fontSize: 12)),
              ),
              if (auto) ...[
                const SizedBox(height: 6),
                Row(children: [
                  Expanded(child: TextField(
                    controller: minCtrl, keyboardType: TextInputType.number, onChanged: (_) => setD(() {}),
                    decoration: const InputDecoration(labelText: 'Selling days needed', helperText: 'Different days with a sale', isDense: true))),
                  const SizedBox(width: 10),
                  Expanded(child: TextField(
                    controller: winCtrl, keyboardType: TextInputType.number, onChanged: (_) => setD(() {}),
                    decoration: const InputDecoration(labelText: 'Out of the last (days)', helperText: 'Period to look at', isDense: true))),
                ]),
                const SizedBox(height: 10),
                Text(
                  (int.tryParse(minCtrl.text.trim()) != null && int.tryParse(winCtrl.text.trim()) != null)
                      ? 'Products with sales on at least ${minCtrl.text.trim()} different days in the last ${winCtrl.text.trim()} days get this category. If a product fits several categories, the one with the most selling days wins. Use 0 for a catch-all such as Non-moving.'
                      : 'Example: 8 selling days out of the last 30 days. If a product fits several categories, the one with the most selling days wins. Use 0 for a catch-all such as Non-moving.',
                  style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
              ],
            ],
          ]),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context, rootNavigator: true).pop(),
              child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () async {
              if (nameCtrl.text.trim().isEmpty) {
                ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('$label name is required')));
                return;
              }
              final orgId = ref.read(currentUserProvider)?.orgId;
              try {
                final rule = <String, dynamic>{};
                if (isMov) {
                  if (auto) {
                    final mn = int.tryParse(minCtrl.text.trim());
                    final wn = int.tryParse(winCtrl.text.trim());
                    if (mn == null || wn == null || wn <= 0 || mn < 0) {
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                          content: Text('Fill both boxes: selling days needed (0 or more) and the period (above 0).')));
                      return;
                    }
                    rule['auto_min_days'] = mn;
                    rule['auto_window_days'] = wn;
                  } else {
                    rule['auto_min_days'] = null;
                    rule['auto_window_days'] = null;
                  }
                }
                if (item == null) {
                  await Supabase.instance.client.from('product_taxonomies').insert({
                    'id': 'ptax_${DateTime.now().millisecondsSinceEpoch}',
                    'org_id': orgId,
                    'taxonomy_type': taxonomyType,
                    'name': nameCtrl.text.trim(),
                    ...rule,
                  });
                } else {
                  await Supabase.instance.client
                      .from('product_taxonomies')
                      .update({'name': nameCtrl.text.trim(), ...rule})
                      .eq('id', item['id']);
                }
                if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
                _showSnack(item == null ? '$label added' : '$label updated');
                _load();
              } catch (e) {
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(friendlyError('That did not save', e))));
                }
              }
            },
            child: Text(item == null ? 'Add' : 'Save'),
          ),
        ],
      )),
    );
  }

  /// Preview what the automatic rules would change, then apply on confirm.
  Future<void> _recalcMovement() async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) return;
    final client = Supabase.instance.client;
    try {
      final r = await client.rpc('recalc_movement_categories', params: {'p_org': orgId, 'p_apply': false});
      final m = r is Map ? Map<String, dynamic>.from(r) : <String, dynamic>{};
      if (!mounted) return;
      if ((m['rules'] as num? ?? 0) == 0) {
        _showSnack('No automatic rules yet. Edit a category and fill its rule first.');
        return;
      }
      final changed = (m['changed'] as num? ?? 0).toInt();
      final sample = [for (final x in (m['sample'] as List? ?? const [])) Map<String, dynamic>.from(x as Map)];
      final ok = await showDialog<bool>(
        context: context,
        builder: (_) => AlertDialog(
          title: const Text('Recalculate movement categories'),
          content: SizedBox(width: 420, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(changed == 0 ? 'Nothing to change — every product already has the right category.' : '$changed product(s) would change category.'),
            if (sample.isNotEmpty) ...[
              const SizedBox(height: 10),
              for (final x in sample)
                Text('• ${x['name']}: ${(x['from'] ?? '').toString().isEmpty ? 'none' : x['from']} → ${x['to']}', style: const TextStyle(fontSize: 13)),
              if (changed > sample.length) Text('…and ${changed - sample.length} more', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
            ],
            const SizedBox(height: 10),
            const Text('This also runs automatically every night.', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
          ])),
          actions: [
            TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Close')),
            if (changed > 0) ElevatedButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Apply')),
          ],
        ),
      );
      if (ok == true) {
        await client.rpc('recalc_movement_categories', params: {'p_org': orgId, 'p_apply': true});
        _showSnack('Movement categories updated');
      }
    } catch (e) {
      _showSnack(friendlyError('Could not recalculate', e));
    }
  }

  /// Brand logo. Only meaningful on `sub_group` — that IS the brand dimension
  /// (Cables → Fast Cables), and it is what retailers are entitled against and
  /// what they browse by. A logo on "Fast Moving" or "Finished Goods" would be
  /// noise, so the control is not offered there.
  Future<void> _uploadLogo(Map<String, dynamic> item) async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) return;
    try {
      final url = await CatalogImageUploader.pickAndUpload(
        orgId: orgId,
        folder: 'brands',
        keyHint: item['id'] as String,
      );
      if (url == null) return; // cancelled
      await Supabase.instance.client
          .from('product_taxonomies')
          .update({'logo_url': url}).eq('id', item['id']);
      await _load();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Logo updated.')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Upload failed: $e')));
      }
    }
  }

  Future<void> _removeLogo(Map<String, dynamic> item) async {
    try {
      await Supabase.instance.client
          .from('product_taxonomies')
          .update({'logo_url': null}).eq('id', item['id']);
      await _load();
    } catch (_) {}
  }

  Future<void> _delete(String id, String taxonomyType) async {
    final label = _taxonomyTypes[taxonomyType] ?? taxonomyType;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text('Delete $label'),
        content: const Text('This cannot be undone.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context, rootNavigator: true).pop(false),
              child: const Text('Cancel')),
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
        await Supabase.instance.client
            .from('product_taxonomies')
            .delete()
            .eq('id', id);
        _showSnack('Deleted');
        _load();
      } catch (e) {
        _showSnack(friendlyError('That did not save', e));
      }
    }
  }

  // ───────────────────────── Units of Measure CRUD ─────────────────────────
  void _showUomDialog(Map<String, dynamic>? uom) {
    final nameCtrl = TextEditingController(text: uom?['name'] ?? '');
    final abbrCtrl = TextEditingController(text: uom?['abbreviation'] ?? '');
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        title: Text(uom == null ? 'Add Unit of Measure' : 'Edit UOM'),
        content: SizedBox(
          width: 400,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(
                    labelText: 'Name *', hintText: 'e.g. Kilogram')),
            const SizedBox(height: 12),
            TextField(
                controller: abbrCtrl,
                decoration: const InputDecoration(
                    labelText: 'Abbreviation *', hintText: 'e.g. kg')),
          ]),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context, rootNavigator: true).pop(),
              child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () async {
              if (nameCtrl.text.trim().isEmpty || abbrCtrl.text.trim().isEmpty) {
                ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Name and abbreviation are required')));
                return;
              }
              final orgId = ref.read(currentUserProvider)?.orgId;
              final data = {
                'org_id': orgId,
                'name': nameCtrl.text.trim(),
                'abbreviation': abbrCtrl.text.trim(),
              };
              try {
                if (uom == null) {
                  final id = 'uom_${DateTime.now().millisecondsSinceEpoch}';
                  await Supabase.instance.client
                      .from('uoms')
                      .insert({...data, 'id': id});
                } else {
                  await Supabase.instance.client
                      .from('uoms')
                      .update(data)
                      .eq('id', uom['id']);
                }
                if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
                _showSnack(uom == null ? 'UOM added' : 'UOM updated');
                _load();
              } catch (e) {
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(friendlyError('That did not save', e))));
                }
              }
            },
            child: Text(uom == null ? 'Add' : 'Save'),
          ),
        ],
      ),
    );
  }

  Future<void> _deleteUom(String id) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Delete UOM'),
        content: const Text(
            'This cannot be undone. Only delete if no products use this UOM.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context, rootNavigator: true).pop(false),
              child: const Text('Cancel')),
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
        await Supabase.instance.client.from('uoms').delete().eq('id', id);
        _showSnack('UOM deleted');
        _load();
      } catch (e) {
        _showSnack(friendlyError('That did not save', e));
      }
    }
  }

  // ─────────────────────────────── Views ───────────────────────────────
  Widget _taxonomyView(String type, String label) {
    final items = _data[type] ?? [];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(children: [
          Text('${items.length} ${label.toLowerCase()} values',
              style: const TextStyle(color: AppTheme.textSecondary)),
          const Spacer(),
          if (type == 'movement_category') ...[
            OutlinedButton.icon(
              onPressed: _recalcMovement,
              icon: const Icon(Icons.autorenew, size: 16),
              label: const Text('Recalculate now'),
            ),
            const SizedBox(width: 8),
          ],
          ElevatedButton.icon(
            onPressed: () => _showDialog(type, null),
            icon: const Icon(Icons.add, size: 16),
            label: Text('Add $label'),
          ),
        ]),
        const SizedBox(height: 12),
        Expanded(
          child: Container(
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AppTheme.border),
            ),
            child: items.isEmpty
                ? Center(
                    child: Text('No $label values yet. Add one to use in products.',
                        style: const TextStyle(color: AppTheme.textSecondary)))
                : ListView.separated(
                    itemCount: items.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, i) {
                      final item = items[i];
                      final isBrand = type == 'sub_group';
                      final logo = item['logo_url'] as String?;
                      return Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 20, vertical: 12),
                        child: Row(children: [
                          if (isBrand) ...[
                            _LogoThumb(url: logo),
                            const SizedBox(width: 12),
                          ],
                          Expanded(
                              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text(item['name'] as String? ?? '',
                                style: const TextStyle(fontWeight: FontWeight.w600)),
                            if (type == 'movement_category')
                              Text(
                                  item['auto_min_days'] == null
                                      ? 'Manual'
                                      : 'Automatic: ${item['auto_min_days']}+ selling days in the last ${item['auto_window_days']} days',
                                  style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                          ])),
                          if (isBrand) ...[
                            TextButton.icon(
                              icon: Icon(
                                  logo == null
                                      ? Icons.add_photo_alternate_outlined
                                      : Icons.swap_horiz,
                                  size: 16),
                              label: Text(logo == null ? 'Add logo' : 'Replace',
                                  style: const TextStyle(fontSize: 12)),
                              onPressed: () => _uploadLogo(item),
                            ),
                            if (logo != null)
                              IconButton(
                                tooltip: 'Remove logo',
                                icon: const Icon(Icons.hide_image_outlined,
                                    size: 17, color: AppTheme.textSecondary),
                                onPressed: () => _removeLogo(item),
                              ),
                          ],
                          IconButton(
                            icon: const Icon(Icons.edit_outlined, size: 18),
                            onPressed: () => _showDialog(type, item),
                          ),
                          IconButton(
                            icon: const Icon(Icons.delete_outline,
                                size: 18, color: AppTheme.danger),
                            onPressed: () => _delete(item['id'] as String, type),
                          ),
                        ]),
                      );
                    },
                  ),
          ),
        ),
      ],
    );
  }

  Widget _uomView() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(children: [
          Text('${_uoms.length} units of measure',
              style: const TextStyle(color: AppTheme.textSecondary)),
          const Spacer(),
          ElevatedButton.icon(
            onPressed: () => _showUomDialog(null),
            icon: const Icon(Icons.add, size: 16),
            label: const Text('Add UOM'),
          ),
        ]),
        const SizedBox(height: 12),
        Expanded(
          child: Container(
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AppTheme.border),
            ),
            child: _uoms.isEmpty
                ? const Center(
                    child: Text('No units yet. Add one to use in products.',
                        style: TextStyle(color: AppTheme.textSecondary)))
                : Column(children: [
                    Container(
                      padding:
                          const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                      decoration: const BoxDecoration(
                        color: AppTheme.background,
                        borderRadius:
                            BorderRadius.vertical(top: Radius.circular(12)),
                      ),
                      child: const Row(children: [
                        Expanded(
                            flex: 3,
                            child: Text('Name',
                                style: TextStyle(
                                    fontWeight: FontWeight.w600,
                                    fontSize: 13,
                                    color: AppTheme.textSecondary))),
                        Expanded(
                            flex: 2,
                            child: Text('Abbreviation',
                                style: TextStyle(
                                    fontWeight: FontWeight.w600,
                                    fontSize: 13,
                                    color: AppTheme.textSecondary))),
                        SizedBox(width: 80),
                      ]),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: ListView.separated(
                        itemCount: _uoms.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (_, i) {
                          final u = _uoms[i];
                          return Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 20, vertical: 12),
                            child: Row(children: [
                              Expanded(
                                  flex: 3,
                                  child: Text(u['name'] as String? ?? '',
                                      style: const TextStyle(
                                          fontWeight: FontWeight.w600))),
                              Expanded(
                                  flex: 2,
                                  child: Text(u['abbreviation'] as String? ?? '',
                                      style: const TextStyle(
                                          color: AppTheme.primary,
                                          fontWeight: FontWeight.w600))),
                              SizedBox(
                                width: 80,
                                child: Row(children: [
                                  IconButton(
                                    icon: const Icon(Icons.edit_outlined, size: 18),
                                    onPressed: () => _showUomDialog(u),
                                  ),
                                  IconButton(
                                    icon: const Icon(Icons.delete_outline,
                                        size: 18, color: AppTheme.danger),
                                    onPressed: () => _deleteUom(u['id'] as String),
                                    tooltip: 'Delete',
                                  ),
                                ]),
                              ),
                            ]),
                          );
                        },
                      ),
                    ),
                  ]),
          ),
        ),
      ],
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
          const Text('Product Classifications',
              style: TextStyle(fontSize: 28, fontWeight: FontWeight.w800)),
          const SizedBox(height: 4),
          const Text(
              'Manage dropdown values for product classification fields and units of measure.',
              style: TextStyle(color: AppTheme.textSecondary)),
          const SizedBox(height: 24),
          TabBar(
            controller: _tabCtrl,
            isScrollable: true,
            labelColor: AppTheme.primary,
            unselectedLabelColor: AppTheme.textSecondary,
            indicatorColor: AppTheme.primary,
            tabs: [
              ..._taxonomyTypes.values.map((label) => Tab(text: label)),
              const Tab(text: 'Units of Measure'),
            ],
          ),
          const SizedBox(height: 16),
          if (_loading)
            const Center(child: CircularProgressIndicator())
          else
            Expanded(
              child: TabBarView(
                controller: _tabCtrl,
                children: [
                  ..._taxonomyTypes.entries.map((e) => _taxonomyView(e.key, e.value)),
                  _uomView(),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Small square preview. Falls back to a neutral placeholder rather than an
/// empty gap, so a brand without a logo still reads as a deliberate row.
class _LogoThumb extends StatelessWidget {
  final String? url;
  const _LogoThumb({this.url});

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 38,
      width: 38,
      decoration: BoxDecoration(
        color: AppTheme.background,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppTheme.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: url == null
          ? const Icon(Icons.sell_outlined,
              size: 17, color: AppTheme.textSecondary)
          : Image.network(url!,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => const Icon(Icons.broken_image_outlined,
                  size: 16, color: AppTheme.textSecondary)),
    );
  }
}
