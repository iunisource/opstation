import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';
import '../../auth/auth_controller.dart';

/// Products → Spec grids.
///
/// A spec family groups products that differ only in their specs (for example
/// MERCURY CIRCLE 12W / 18W / 24W in 3000K / 4000K / 6500K). Each family is
/// its own record (spec_families); each cell of its grid is a real product
/// (products.spec_family_id / spec_row / spec_col). The salesperson app shows a
/// family as one card when "Spec grids on the order screen" is on.
///
/// A product can be in one family only. An empty cell means "not made" and
/// shows as a dash in the app. "Find families" reads specs from product names
/// and suggests families; nothing is saved until a family is reviewed and saved.
class ErpSpecGridsScreen extends ConsumerStatefulWidget {
  const ErpSpecGridsScreen({super.key, this.familyId});

  /// Opens this family straight away (from the product dialog).
  final String? familyId;

  @override
  ConsumerState<ErpSpecGridsScreen> createState() => _ErpSpecGridsScreenState();
}

const _sep = '\u0001';
String _cellKey(String row, String col) => '$row$_sep$col';

/// One family being looked at / edited (saved, suggested or new).
class _Draft {
  _Draft({
    required this.key,
    this.id,
    this.suggested = false,
    String name = '',
    String rowsLabel = 'Size',
    String colsLabel = 'Type',
    List<String>? rows,
    List<String>? cols,
    Map<String, String>? cells,
    List<String>? loose,
    this.active = true,
  })  : name = TextEditingController(text: name),
        rowsLabel = TextEditingController(text: rowsLabel),
        colsLabel = TextEditingController(text: colsLabel),
        rows = rows ?? [],
        cols = cols ?? [],
        cells = cells ?? {},
        loose = loose ?? [];

  final String key; // list key: 'f:<id>', 'sug_<n>' or 'new_<n>'
  String? id; // saved spec_families.id
  bool suggested;
  final TextEditingController name;
  final TextEditingController rowsLabel;
  final TextEditingController colsLabel;
  List<String> rows;
  List<String> cols;
  Map<String, String> cells; // _cellKey(row, col) -> product id
  List<String> loose; // family products not placed in a cell
  bool active;

  int get placed => cells.length;

  void dispose() {
    name.dispose();
    rowsLabel.dispose();
    colsLabel.dispose();
  }
}

class _ErpSpecGridsScreenState extends ConsumerState<ErpSpecGridsScreen> {
  String? get _orgId => ref.read(currentUserProvider)?.orgId;

  bool _loading = true;
  bool _needsUpdate = false; // spec grid table / columns missing
  String? _loadError;
  bool _saving = false;

  List<Map<String, dynamic>> _families = [];
  final Map<String, Map<String, dynamic>> _products = {}; // id -> product
  final List<_Draft> _suggestions = [];
  final List<_Draft> _newDrafts = [];
  int _draftSeq = 0;

  _Draft? _sel;
  bool _dirty = false;
  String _listSearch = '';

  /// Product main groups chosen for setting up families. Empty = all groups.
  /// Saved for the whole organisation in app_config (spec_grids.main_groups).
  Set<String> _mainGroups = {};

  List<String> get _groupChoices {
    final g = <String>{
      for (final p in _products.values)
        if ('${p['product_main_group'] ?? ''}'.trim().isNotEmpty) '${p['product_main_group']}'.trim(),
    }.toList()
      ..sort();
    return g;
  }

  bool _inChosenGroups(Map<String, dynamic> p) =>
      _mainGroups.isEmpty || _mainGroups.contains('${p['product_main_group'] ?? ''}'.trim());

  /// Products offered for the grid: those in the chosen groups, plus anything
  /// already in the family being edited (so existing cells always show).
  Map<String, Map<String, dynamic>> _pickable(_Draft d) {
    if (_mainGroups.isEmpty) return _products;
    final keep = <String>{...d.cells.values, ...d.loose};
    return {
      for (final e in _products.entries)
        if (_inChosenGroups(e.value) || keep.contains(e.key) || (d.id != null && e.value['spec_family_id'] == d.id)) e.key: e.value,
    };
  }
  String? _openedFamily; // familyId from the link, once handled

  final _rowAddCtrl = TextEditingController();
  final _colAddCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant ErpSpecGridsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.familyId != oldWidget.familyId) _openLinkedFamily();
  }

  @override
  void dispose() {
    _rowAddCtrl.dispose();
    _colAddCtrl.dispose();
    for (final d in _suggestions) {
      d.dispose();
    }
    for (final d in _newDrafts) {
      d.dispose();
    }
    final sel = _sel;
    if (sel != null && !_suggestions.contains(sel) && !_newDrafts.contains(sel)) sel.dispose();
    super.dispose();
  }

  /// Disposes a draft's text boxes once the frame that still shows them is gone.
  void _disposeLater(_Draft d) {
    WidgetsBinding.instance.addPostFrameCallback((_) => d.dispose());
  }

  bool _isMissingUpdate(Object e) {
    if (e is PostgrestException) {
      final code = e.code ?? '';
      final msg = e.message.toLowerCase();
      return code == '42P01' || code == '42703' || code == 'PGRST204' || code == 'PGRST205' ||
          msg.contains('spec_famil') || msg.contains('spec_row') || msg.contains('spec_col') ||
          msg.contains('does not exist') || msg.contains('schema cache');
    }
    return false;
  }

  Future<void> _load({String? selectId}) async {
    final orgId = _orgId;
    if (orgId == null) return;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    final client = Supabase.instance.client;
    try {
      final fams = await client
          .from('spec_families')
          .select('id, name, rows_label, cols_label, row_order, col_order, is_active, updated_at')
          .eq('org_id', orgId)
          .order('name');
      final prods = <String, Map<String, dynamic>>{};
      for (var from = 0;; from += 1000) {
        final rows = await client
            .from('products')
            .select('id, name, sku, is_active, spec_family_id, spec_row, spec_col, product_main_group')
            .eq('org_id', orgId)
            .order('name')
            .range(from, from + 999);
        for (final r in rows as List) {
          prods['${r['id']}'] = Map<String, dynamic>.from(r);
        }
        if (rows.length < 1000 || from > 200000) break;
      }
      var chosen = <String>{};
      try {
        final cfg = await client
            .from('app_config')
            .select('value')
            .eq('org_id', orgId)
            .eq('key', 'spec_grids.main_groups')
            .limit(1);
        if ((cfg as List).isNotEmpty) {
          final v = jsonDecode('${cfg.first['value'] ?? '[]'}');
          if (v is List) chosen = {for (final x in v) '$x'};
        }
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _mainGroups = chosen;
        _families = List<Map<String, dynamic>>.from(fams as List);
        _products
          ..clear()
          ..addAll(prods);
        _loading = false;
        _needsUpdate = false;
      });
      if (selectId != null) {
        _selectFamily(selectId, force: true);
      } else if (_sel != null && _sel!.id != null) {
        _selectFamily(_sel!.id!, force: true);
      }
      _openLinkedFamily();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        if (_isMissingUpdate(e)) {
          _needsUpdate = true;
        } else {
          _loadError = friendlyError('Could not load spec grids', e);
        }
      });
    }
  }

  void _openLinkedFamily() {
    final id = widget.familyId;
    if (id == null || id.isEmpty || id == _openedFamily || _loading) return;
    _openedFamily = id;
    if (_families.any((f) => f['id'] == id)) _selectFamily(id, force: true);
  }

  // ── Building drafts ──────────────────────────────────────────────────────

  List<String> _strList(dynamic v) => v is List ? [for (final x in v) '$x'] : <String>[];

  _Draft _draftFromFamily(Map<String, dynamic> f) {
    final id = '${f['id']}';
    final rows = _strList(f['row_order']);
    final cols = _strList(f['col_order']);
    final cells = <String, String>{};
    final loose = <String>[];
    final members = _products.values.where((p) => p['spec_family_id'] == id).toList()
      ..sort((a, b) => '${a['name']}'.compareTo('${b['name']}'));
    for (final p in members) {
      final r = '${p['spec_row'] ?? ''}'.trim();
      final c = '${p['spec_col'] ?? ''}'.trim();
      if (r.isEmpty || c.isEmpty) {
        loose.add('${p['id']}');
        continue;
      }
      // Keep values the saved order is missing, so nothing is lost.
      if (!rows.contains(r)) rows.add(r);
      if (!cols.contains(c)) cols.add(c);
      final k = _cellKey(r, c);
      if (cells.containsKey(k)) {
        loose.add('${p['id']}');
      } else {
        cells[k] = '${p['id']}';
      }
    }
    return _Draft(
      key: 'f:$id',
      id: id,
      name: '${f['name'] ?? ''}',
      rowsLabel: '${f['rows_label'] ?? 'Size'}',
      colsLabel: '${f['cols_label'] ?? 'Type'}',
      rows: rows,
      cols: cols,
      cells: cells,
      loose: loose,
      active: f['is_active'] != false,
    );
  }

  Future<bool> _confirmLeave() async {
    if (!_dirty || _sel == null || _sel!.id == null) return true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Leave without saving?'),
        content: Text('Your changes to "${_sel!.name.text.trim()}" are not saved yet.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Keep editing')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Leave')),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _selectFamily(String id, {bool force = false}) async {
    if (!force && !await _confirmLeave()) return;
    final f = _families.firstWhere((x) => x['id'] == id, orElse: () => const {});
    if (f.isEmpty || !mounted) return;
    final old = _sel;
    setState(() {
      _sel = _draftFromFamily(f);
      _dirty = false;
    });
    if (old != null && old.id != null && old != _sel) _disposeLater(old);
  }

  Future<void> _selectDraft(_Draft d) async {
    if (!await _confirmLeave()) return;
    final old = _sel;
    setState(() {
      _sel = d;
      _dirty = false;
    });
    if (old != null && old.id != null && old != d) _disposeLater(old);
  }

  Future<void> _newFamily() async {
    if (!await _confirmLeave()) return;
    final d = _Draft(key: 'new_${_draftSeq++}', rowsLabel: 'Size', colsLabel: 'Colour');
    final old = _sel;
    setState(() {
      _newDrafts.add(d);
      _sel = d;
      _dirty = false;
    });
    if (old != null && old.id != null) _disposeLater(old);
  }

  void _touch(VoidCallback fn) {
    setState(() {
      fn();
      _dirty = true;
    });
  }

  // ── Find families from product names ─────────────────────────────────────

  Future<void> _findFamilies() async {
    final found = _suggestFromNames();
    // Drop suggestions that are already listed (same products).
    final known = {
      for (final s in _suggestions) ([...s.cells.values]..sort()).join(','),
    };
    var added = 0;
    setState(() {
      for (final d in found) {
        final sig = ([...d.cells.values]..sort()).join(',');
        if (known.contains(sig)) {
          d.dispose();
          continue;
        }
        known.add(sig);
        _suggestions.add(d);
        added++;
      }
    });
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Find families'),
        content: Text(added == 0
            ? 'No new families found. Families are suggested for products whose names differ only in specs '
                'such as watt, amp, length, colour or poles (12W, 32A, 8 yd, 6500K, 2P), and that are not in a family yet.'
            : 'Found $added suggested ${added == 1 ? 'family' : 'families'}. They are listed as "Suggested". '
                'Open each one, check it and press Save family. Nothing changes until you save.'),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
      ),
    );
  }

  static const _colourWords = {
    'RED', 'BLUE', 'GREEN', 'YELLOW', 'BLACK', 'WHITE', 'GREY', 'GRAY', 'BROWN', 'ORANGE',
    'PINK', 'PURPLE', 'SILVER', 'GOLD', 'GOLDEN', 'WARM', 'COOL', 'DAYLIGHT', 'NATURAL',
    'WW', 'CW', 'NW', 'RGB', 'MULTI',
  };
  static const _lengthUnits = {
    'YD': 'yd', 'YDS': 'yd', 'YARD': 'yd', 'YARDS': 'yd',
    'M': 'm', 'MTR': 'm', 'MTRS': 'm', 'METER': 'm', 'METERS': 'm', 'METRE': 'm', 'METRES': 'm',
    'FT': 'ft', 'FEET': 'ft',
  };

  String _num(String s) {
    final d = double.tryParse(s);
    if (d == null) return s;
    return d == d.roundToDouble() ? d.toStringAsFixed(0) : '$d';
  }

  String _title(String s) => s.isEmpty ? s : '${s[0]}${s.substring(1).toLowerCase()}';

  /// Reads specs from one product name: kind -> shown value, plus the rest of
  /// the name (the family part).
  (Map<String, String>, String) _readSpecs(String rawName) {
    final tokens = rawName
        .toUpperCase()
        .split(RegExp(r'[\s,/()\[\]]+'))
        .where((t) => t.isNotEmpty)
        .toList();
    final specs = <String, String>{};
    final rest = <String>[];
    final watt = RegExp(r'^(\d+(?:\.\d+)?)W$');
    final amp = RegExp(r'^(\d+(?:\.\d+)?)A$');
    final cct = RegExp(r'^(\d{4})K$');
    final pole = RegExp(r'^([1-4])P(\+N)?$');
    final mm = RegExp(r'^(\d+(?:\.\d+)?)(MM|SQMM)$');
    final lenJoined = RegExp(r'^(\d+(?:\.\d+)?)(YD|YDS|YARDS?|M|MTRS?|METERS?|METRES?|FT|FEET)$');
    final number = RegExp(r'^\d+(?:\.\d+)?$');
    void put(String kind, String value, String token) {
      if (specs.containsKey(kind)) {
        rest.add(token); // a second value of the same kind stays in the name
      } else {
        specs[kind] = value;
      }
    }

    for (var i = 0; i < tokens.length; i++) {
      final t = tokens[i];
      RegExpMatch? m;
      if ((m = watt.firstMatch(t)) != null) {
        put('watt', '${_num(m!.group(1)!)}W', t);
      } else if ((m = amp.firstMatch(t)) != null) {
        put('amp', '${_num(m!.group(1)!)}A', t);
      } else if ((m = cct.firstMatch(t)) != null) {
        put('cct', '${m!.group(1)}K', t);
      } else if ((m = pole.firstMatch(t)) != null) {
        put('pole', '${m!.group(1)}P${m.group(2) ?? ''}', t);
      } else if ((m = mm.firstMatch(t)) != null) {
        put('mm', '${_num(m!.group(1)!)} mm', t);
      } else if ((m = lenJoined.firstMatch(t)) != null) {
        put('length', '${_num(m!.group(1)!)} ${_lengthUnits[m.group(2)!] ?? m.group(2)!.toLowerCase()}', t);
      } else if (number.hasMatch(t) && i + 1 < tokens.length && _lengthUnits.containsKey(tokens[i + 1])) {
        put('length', '${_num(t)} ${_lengthUnits[tokens[i + 1]]}', '$t ${tokens[i + 1]}');
        i++;
      } else if (_colourWords.contains(t)) {
        put('colour', _title(t), t);
      } else {
        rest.add(t);
      }
    }
    return (specs, rest.join(' ').replaceAll(RegExp(r'\s*-\s*'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim());
  }

  static const _kindLabel = {
    'watt': 'Watt', 'amp': 'Amp', 'cct': 'Colour', 'pole': 'Pole',
    'mm': 'Size', 'length': 'Length', 'colour': 'Colour',
  };
  // Sizes go down the rows; colours / types across.
  static const _rowPriority = ['watt', 'amp', 'mm', 'length', 'pole', 'cct', 'colour'];

  double? _lead(String v) => double.tryParse(RegExp(r'^\d+(?:\.\d+)?').stringMatch(v) ?? '');

  List<String> _sortValues(Iterable<String> values) {
    final list = values.toSet().toList();
    list.sort((a, b) {
      final x = _lead(a), y = _lead(b);
      if (x != null && y != null && x != y) return x.compareTo(y);
      if (x != null && y == null) return -1;
      if (x == null && y != null) return 1;
      return a.compareTo(b);
    });
    return list;
  }

  List<_Draft> _suggestFromNames() {
    // Products already in a family, or already in a listed suggestion, are left out.
    final taken = <String>{
      for (final s in _suggestions) ...s.cells.values,
      for (final s in _suggestions) ...s.loose,
    };
    final groups = <String, List<(String, Map<String, String>)>>{};
    final baseOf = <String, String>{};
    for (final p in _products.values) {
      if (p['is_active'] == false) continue;
      if (!_inChosenGroups(p)) continue;
      if ('${p['spec_family_id'] ?? ''}'.isNotEmpty) continue;
      final id = '${p['id']}';
      if (taken.contains(id)) continue;
      final (specs, base) = _readSpecs('${p['name'] ?? ''}');
      if (specs.isEmpty || base.isEmpty) continue;
      final kinds = specs.keys.toList()..sort();
      final key = '$base|${kinds.join(',')}';
      groups.putIfAbsent(key, () => []).add((id, specs));
      baseOf[key] = base;
    }
    final out = <_Draft>[];
    final keys = groups.keys.toList()..sort();
    for (final key in keys) {
      final members = groups[key]!;
      if (members.length < 2) continue;
      final kinds = members.first.$2.keys.toList();
      final varying = [
        for (final k in kinds)
          if (members.map((m) => m.$2[k]).toSet().length > 1) k,
      ];
      if (varying.isEmpty) continue; // same specs, only duplicates
      varying.sort((a, b) => _rowPriority.indexOf(a).compareTo(_rowPriority.indexOf(b)));
      final rowKind = varying.first;
      final colKinds = varying.skip(1).toList();
      String colOf(Map<String, String> s) =>
          colKinds.isEmpty ? 'Standard' : colKinds.map((k) => s[k] ?? '').join(' ');
      final rows = _sortValues(members.map((m) => m.$2[rowKind]!));
      final cols = colKinds.isEmpty ? ['Standard'] : _sortValues(members.map((m) => colOf(m.$2)));
      final cells = <String, String>{};
      final loose = <String>[];
      for (final m in members) {
        final k = _cellKey(m.$2[rowKind]!, colOf(m.$2));
        if (cells.containsKey(k)) {
          loose.add(m.$1);
        } else {
          cells[k] = m.$1;
        }
      }
      final base = baseOf[key]!;
      final name = base.split(' ').map(_title).join(' ');
      out.add(_Draft(
        key: 'sug_${_draftSeq++}',
        suggested: true,
        name: name,
        rowsLabel: _kindLabel[rowKind] ?? 'Size',
        colsLabel: colKinds.isEmpty ? 'Type' : colKinds.map((k) => _kindLabel[k] ?? k).toSet().join(' and '),
        rows: rows,
        cols: cols,
        cells: cells,
        loose: loose,
      ));
    }
    return out;
  }

  // ── Save / remove ────────────────────────────────────────────────────────

  Future<void> _save() async {
    final d = _sel;
    final orgId = _orgId;
    if (d == null || orgId == null) return;
    final name = d.name.text.trim();
    if (name.isEmpty) {
      _snack('Give the family a name');
      return;
    }
    if (d.rows.isEmpty || d.cols.isEmpty) {
      _snack('Add at least one row and one column');
      return;
    }
    // Products placed here leave any other family (one family per product).
    final moving = <String>{};
    for (final pid in d.cells.values) {
      final fam = '${_products[pid]?['spec_family_id'] ?? ''}';
      if (fam.isNotEmpty && fam != d.id) moving.add(fam);
    }
    if (moving.isNotEmpty) {
      final names = moving.map((id) => '${_families.firstWhere((f) => f['id'] == id, orElse: () => const {})['name'] ?? 'another family'}').toSet().join(', ');
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Move products?'),
          content: Text('Some products in this grid are in $names now. A product can be in one family only, '
              'so saving takes them out of there.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
          ],
        ),
      );
      if (ok != true) return;
    }
    setState(() => _saving = true);
    final client = Supabase.instance.client;
    try {
      final header = <String, dynamic>{
        'org_id': orgId,
        'name': name,
        'rows_label': d.rowsLabel.text.trim().isEmpty ? 'Size' : d.rowsLabel.text.trim(),
        'cols_label': d.colsLabel.text.trim().isEmpty ? 'Type' : d.colsLabel.text.trim(),
        'row_order': d.rows,
        'col_order': d.cols,
        'is_active': d.active,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      };
      String id;
      if (d.id != null) {
        id = d.id!;
        await client.from('spec_families').upsert({...header, 'id': id});
      } else {
        final row = await client
            .from('spec_families')
            .insert({...header, 'created_by': ref.read(currentUserProvider)?.id})
            .select('id')
            .single();
        id = '${row['id']}';
        d.id = id; // a retry after a failed placement updates instead of adding again
      }
      final cells = [
        for (final e in d.cells.entries)
          {
            'product_id': e.value,
            'row': e.key.split(_sep).first,
            'col': e.key.split(_sep).last,
          },
      ];
      await client.rpc('spec_family_place', params: {'p_id': id, 'p_cells': cells});
      if (!mounted) return;
      setState(() {
        _saving = false;
        _dirty = false;
        _suggestions.remove(d);
        _newDrafts.remove(d);
      });
      _snack('Family "$name" saved');
      await _load(selectId: id);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      _snack(_isMissingUpdate(e)
          ? 'Run the latest database update to use spec grids.'
          : friendlyError('The family did not save', e));
    }
  }

  Future<void> _remove() async {
    final d = _sel;
    if (d == null) return;
    if (d.id == null) {
      // Not saved: just drop the suggestion / new draft.
      setState(() {
        _suggestions.remove(d);
        _newDrafts.remove(d);
        _sel = null;
        _dirty = false;
      });
      _disposeLater(d);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Remove family?'),
        content: Text('"${d.name.text.trim()}" will be removed. Its ${d.placed + d.loose.length} products stay; '
            'they are only taken out of this grid, and show as single lines in the app.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger, foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _saving = true);
    try {
      await Supabase.instance.client.rpc('spec_family_remove', params: {'p_id': d.id});
      if (!mounted) return;
      setState(() {
        _saving = false;
        _sel = null;
        _dirty = false;
      });
      _disposeLater(d);
      _snack('Family removed');
      await _load();
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      _snack(friendlyError('The family was not removed', e));
    }
  }

  void _snack(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating));
  }

  // ── Editing rows / columns / cells ───────────────────────────────────────

  void _addValue({required bool row}) {
    final d = _sel;
    if (d == null) return;
    final ctrl = row ? _rowAddCtrl : _colAddCtrl;
    final v = ctrl.text.trim();
    if (v.isEmpty) return;
    final list = row ? d.rows : d.cols;
    if (list.any((x) => x.toLowerCase() == v.toLowerCase())) {
      _snack('"$v" is already there');
      return;
    }
    _touch(() => list.add(v));
    ctrl.clear();
  }

  void _removeValue(String v, {required bool row}) {
    final d = _sel;
    if (d == null) return;
    _touch(() {
      final list = row ? d.rows : d.cols;
      list.remove(v);
      final gone = d.cells.entries
          .where((e) => row ? e.key.split(_sep).first == v : e.key.split(_sep).last == v)
          .toList();
      for (final e in gone) {
        d.cells.remove(e.key);
        if (!d.loose.contains(e.value)) d.loose.add(e.value);
      }
    });
  }

  void _moveValue(String v, int by, {required bool row}) {
    final d = _sel;
    if (d == null) return;
    final list = row ? d.rows : d.cols;
    final i = list.indexOf(v);
    final j = i + by;
    if (i < 0 || j < 0 || j >= list.length) return;
    _touch(() {
      list.removeAt(i);
      list.insert(j, v);
    });
  }

  Future<void> _renameValue(String v, {required bool row}) async {
    final d = _sel;
    if (d == null) return;
    final ctrl = TextEditingController(text: v);
    final next = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(row ? 'Rename row' : 'Rename column'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          onSubmitted: (x) => Navigator.pop(ctx, x),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('Rename')),
        ],
      ),
    );
    final n = next?.trim() ?? '';
    if (n.isEmpty || n == v) return;
    final list = row ? d.rows : d.cols;
    if (list.any((x) => x != v && x.toLowerCase() == n.toLowerCase())) {
      _snack('"$n" is already there');
      return;
    }
    _touch(() {
      list[list.indexOf(v)] = n;
      final moved = <String, String>{};
      d.cells.removeWhere((k, pid) {
        final parts = k.split(_sep);
        if (row ? parts.first == v : parts.last == v) {
          moved[row ? _cellKey(n, parts.last) : _cellKey(parts.first, n)] = pid;
          return true;
        }
        return false;
      });
      d.cells.addAll(moved);
    });
  }

  Future<void> _chooseGroups() async {
    final choices = _groupChoices;
    final draft = {..._mainGroups};
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: const Text('Product groups for spec grids'),
          content: SizedBox(
            width: 380,
            child: choices.isEmpty
                ? const Text('No product groups found.')
                : Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Text(
                        'Only products from the groups you tick are offered when setting up families. '
                        'Leave all unticked to use every group.',
                        style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
                    const SizedBox(height: 8),
                    Flexible(
                      child: SingleChildScrollView(
                        child: Column(children: [
                          for (final g in choices)
                            CheckboxListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              value: draft.contains(g),
                              title: Text(g),
                              onChanged: (v) => setD(() => v == true ? draft.add(g) : draft.remove(g)),
                            ),
                        ]),
                      ),
                    ),
                  ]),
          ),
          actions: [
            if (draft.isNotEmpty) TextButton(onPressed: () => setD(draft.clear), child: const Text('All groups')),
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _mainGroups = draft);
    try {
      final orgId = _orgId;
      if (orgId == null) return;
      final c = Supabase.instance.client;
      await c.from('app_config').upsert({
        'org_id': orgId,
        'key': 'spec_grids.main_groups',
        'value': jsonEncode(draft.toList()..sort()),
      }, onConflict: 'key,org_id,branch_id');
      final back = await c.from('app_config').select('value').eq('org_id', orgId).eq('key', 'spec_grids.main_groups').limit(1);
      if ((back as List).isEmpty) throw StateError('not kept');
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Changed here, but could not be saved for others ($e).')));
      }
    }
  }

  Future<void> _pickCell(String r, String c) async {
    final d = _sel;
    if (d == null) return;
    final current = d.cells[_cellKey(r, c)];
    final res = await showDialog<_PickResult>(
      context: context,
      builder: (_) => _ProductPicker(
        title: '${d.rowsLabel.text.trim().isEmpty ? 'Row' : d.rowsLabel.text.trim()} $r · '
            '${d.colsLabel.text.trim().isEmpty ? 'Column' : d.colsLabel.text.trim()} $c',
        products: _pickable(d),
        families: {for (final f in _families) '${f['id']}': '${f['name'] ?? ''}'},
        familyId: d.id,
        current: current,
        loose: d.loose,
        placedHere: d.cells.values.toSet(),
      ),
    );
    if (res == null || !mounted) return;
    _touch(() {
      final k = _cellKey(r, c);
      if (res.clear) {
        final old = d.cells.remove(k);
        if (old != null && !d.loose.contains(old)) d.loose.add(old);
        return;
      }
      final pid = res.productId!;
      // A product sits in one cell: take it from where it was.
      d.cells.removeWhere((_, v) => v == pid);
      d.loose.remove(pid);
      final old = d.cells[k];
      if (old != null && old != pid && !d.loose.contains(old)) d.loose.add(old);
      d.cells[k] = pid;
    });
  }

  // ── UI ───────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final narrow = MediaQuery.of(context).size.width < 900;
    final header = Wrap(
      spacing: 10,
      runSpacing: 10,
      crossAxisAlignment: WrapCrossAlignment.center,
      alignment: WrapAlignment.spaceBetween,
      children: [
        const Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          Text('Products', style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
          Text('Spec grids', style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
        ]),
        if (!_needsUpdate && !_loading && _loadError == null)
          Wrap(spacing: 10, runSpacing: 8, children: [
            OutlinedButton.icon(
              icon: const Icon(Icons.filter_alt_outlined, size: 18),
              label: Text(_mainGroups.isEmpty
                  ? 'Product groups: all'
                  : _mainGroups.length == 1
                      ? 'Product group: ${_mainGroups.first}'
                      : 'Product groups: ${_mainGroups.length} chosen'),
              onPressed: _saving ? null : _chooseGroups,
            ),
            OutlinedButton.icon(
              icon: const Icon(Icons.auto_awesome_outlined, size: 18),
              label: const Text('Find families from product names'),
              onPressed: _saving ? null : _findFamilies,
            ),
            ElevatedButton.icon(
              icon: const Icon(Icons.add, size: 18),
              label: const Text('New family'),
              onPressed: _saving ? null : _newFamily,
            ),
          ]),
      ],
    );

    Widget body;
    if (_loading) {
      body = const Center(child: CircularProgressIndicator());
    } else if (_needsUpdate) {
      body = _message(Icons.update, 'Run the latest database update to use spec grids.');
    } else if (_loadError != null) {
      body = _message(Icons.error_outline, _loadError!, retry: true);
    } else if (narrow) {
      body = ListView(children: [
        SizedBox(height: 320, child: _familyList()),
        const SizedBox(height: 16),
        _editor(scroll: false),
      ]);
    } else {
      body = Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SizedBox(width: 340, child: _familyList()),
        const SizedBox(width: 20),
        Expanded(child: _editor(scroll: true)),
      ]);
    }

    return Container(
      color: AppTheme.background,
      padding: EdgeInsets.all(narrow ? 16 : 24),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        header,
        const SizedBox(height: 14),
        if (!_needsUpdate && !_loading && _loadError == null) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: AppTheme.primary.withOpacity(0.06),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AppTheme.primary.withOpacity(0.25)),
            ),
            child: const Text(
              'A family shows as one card on the salesperson\'s order screen, one spec by another (for example watt by colour). '
              'Opstation can read specs such as watt, amp, length, colour or poles (12W, 32A, 8 yd, 6500K, 2P) from product names '
              'and suggest families. Nothing changes until you review a family and save it. A product can be in one family only.',
              style: TextStyle(fontSize: 12.5, color: AppTheme.primaryDark, height: 1.45),
            ),
          ),
          const SizedBox(height: 14),
        ],
        Expanded(child: body),
      ]),
    );
  }

  Widget _message(IconData icon, String text, {bool retry = false}) {
    return Center(
      child: Container(
        constraints: const BoxConstraints(maxWidth: 460),
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppTheme.border),
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 36, color: AppTheme.textSecondary),
          const SizedBox(height: 12),
          Text(text, textAlign: TextAlign.center, style: const TextStyle(fontSize: 14, color: AppTheme.textPrimary)),
          if (retry) ...[
            const SizedBox(height: 12),
            OutlinedButton(onPressed: _load, child: const Text('Try again')),
          ],
        ]),
      ),
    );
  }

  int _memberCount(String familyId) =>
      _products.values.where((p) => p['spec_family_id'] == familyId).length;

  Widget _familyList() {
    final q = _listSearch.trim().toLowerCase();
    bool match(String name) => q.isEmpty || name.toLowerCase().contains(q);
    final tiles = <Widget>[];

    Widget tile({
      required String name,
      required String sub,
      required String tag,
      required Color tagColor,
      required bool selected,
      required VoidCallback onTap,
    }) {
      return Material(
        color: selected ? AppTheme.primary.withOpacity(0.07) : Colors.white,
        child: InkWell(
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppTheme.border))),
            child: Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(name.isEmpty ? 'Untitled family' : name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 2),
                  Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
                ]),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(color: tagColor.withOpacity(0.12), borderRadius: BorderRadius.circular(999)),
                child: Text(tag, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: tagColor)),
              ),
            ]),
          ),
        ),
      );
    }

    for (final d in _newDrafts) {
      if (!match(d.name.text)) continue;
      tiles.add(tile(
        name: d.name.text.trim(),
        sub: 'Not saved yet',
        tag: 'New',
        tagColor: AppTheme.primary,
        selected: _sel == d,
        onTap: () => _selectDraft(d),
      ));
    }
    for (final d in _suggestions) {
      if (!match(d.name.text)) continue;
      tiles.add(tile(
        name: d.name.text.trim(),
        sub: '${d.placed + d.loose.length} products · ${d.rows.length} × ${d.cols.length} · '
            '${d.rowsLabel.text} by ${d.colsLabel.text.toLowerCase()}',
        tag: 'Suggested',
        tagColor: AppTheme.warning,
        selected: _sel == d,
        onTap: () => _selectDraft(d),
      ));
    }
    for (final f in _families) {
      final name = '${f['name'] ?? ''}';
      if (!match(name)) continue;
      final id = '${f['id']}';
      final rows = _strList(f['row_order']).length;
      final cols = _strList(f['col_order']).length;
      final active = f['is_active'] != false;
      tiles.add(tile(
        name: name,
        sub: '${_memberCount(id)} products · $rows × $cols · '
            '${f['rows_label'] ?? 'Size'} by ${'${f['cols_label'] ?? 'Type'}'.toLowerCase()}',
        tag: active ? 'Set' : 'Hidden',
        tagColor: active ? AppTheme.success : AppTheme.textSecondary,
        selected: _sel?.id == id,
        onTap: () => _selectFamily(id),
      ));
    }

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppTheme.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
          child: TextField(
            onChanged: (v) => setState(() => _listSearch = v),
            decoration: const InputDecoration(
              isDense: true,
              hintText: 'Search families',
              prefixIcon: Icon(Icons.search, size: 18),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
          child: Text(
            'Families · ${_families.length} saved${_suggestions.isEmpty ? '' : ' · ${_suggestions.length} suggested'}',
            style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: AppTheme.textSecondary),
          ),
        ),
        const Divider(height: 1, color: AppTheme.border),
        Expanded(
          child: tiles.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Text(
                      q.isNotEmpty
                          ? 'No families match "$_listSearch"'
                          : 'No families yet. Press "Find families from product names" or "New family".',
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary),
                    ),
                  ),
                )
              : ListView(children: tiles),
        ),
      ]),
    );
  }

  Widget _editor({required bool scroll}) {
    final d = _sel;
    final box = BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: AppTheme.border),
    );
    if (d == null) {
      return Container(
        decoration: box,
        padding: const EdgeInsets.all(40),
        alignment: scroll ? Alignment.center : null,
        child: const Text('Pick a family on the left, or press New family.',
            textAlign: TextAlign.center, style: TextStyle(color: AppTheme.textSecondary)),
      );
    }

    final content = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (d.suggested)
        Container(
          margin: const EdgeInsets.only(bottom: 14),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: AppTheme.warning.withOpacity(0.10),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppTheme.warning.withOpacity(0.35)),
          ),
          child: const Text(
            'Suggested from product names. Check the name, rows and columns, then press Save family. '
            'Discard it if it is not a real family.',
            style: TextStyle(fontSize: 12.5, color: AppTheme.textPrimary),
          ),
        ),
      Wrap(spacing: 12, runSpacing: 12, children: [
        SizedBox(
          width: 320,
          child: TextField(
            controller: d.name,
            onChanged: (_) => _touch(() {}),
            decoration: const InputDecoration(labelText: 'Family name', isDense: true),
          ),
        ),
        SizedBox(
          width: 150,
          child: TextField(
            controller: d.rowsLabel,
            onChanged: (_) => _touch(() {}),
            decoration: const InputDecoration(labelText: 'Rows are', hintText: 'e.g. Watt', isDense: true),
          ),
        ),
        SizedBox(
          width: 150,
          child: TextField(
            controller: d.colsLabel,
            onChanged: (_) => _touch(() {}),
            decoration: const InputDecoration(labelText: 'Columns are', hintText: 'e.g. Colour', isDense: true),
          ),
        ),
        Row(mainAxisSize: MainAxisSize.min, children: [
          Switch(
            value: d.active,
            activeColor: AppTheme.primary,
            onChanged: (v) => _touch(() => d.active = v),
          ),
          const Text('Show in the app', style: TextStyle(fontSize: 13)),
        ]),
      ]),
      const SizedBox(height: 18),
      _valueEditor(d, row: true),
      const SizedBox(height: 12),
      _valueEditor(d, row: false),
      const SizedBox(height: 18),
      const Text('How it shows in the app', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700)),
      const SizedBox(height: 8),
      _grid(d),
      const SizedBox(height: 8),
      const Text(
        'Click a cell to place or change its product. An empty cell shows as a dash in the app, '
        'so salespeople see that size is not made.',
        style: TextStyle(fontSize: 12, color: AppTheme.textSecondary),
      ),
      const SizedBox(height: 14),
      const Divider(height: 1, color: AppTheme.border),
      const SizedBox(height: 12),
      const Text('Not placed yet', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700)),
      const SizedBox(height: 4),
      Text(
        d.loose.isEmpty
            ? 'None, every product is placed.'
            : 'Click an empty cell above to place these. Products left here are taken out of the family when you save.',
        style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary),
      ),
      if (d.loose.isNotEmpty) ...[
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final pid in d.loose)
            Container(
              padding: const EdgeInsets.fromLTRB(10, 4, 4, 4),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: AppTheme.textSecondary.withOpacity(0.5)),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Text('${_products[pid]?['name'] ?? pid}', style: const TextStyle(fontSize: 12)),
                const SizedBox(width: 2),
                InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () => _touch(() => d.loose.remove(pid)),
                  child: const Padding(
                    padding: EdgeInsets.all(3),
                    child: Icon(Icons.close, size: 14, color: AppTheme.textSecondary),
                  ),
                ),
              ]),
            ),
        ]),
      ],
      const SizedBox(height: 18),
      Wrap(alignment: WrapAlignment.end, spacing: 10, runSpacing: 8, children: [
        OutlinedButton(
          style: OutlinedButton.styleFrom(foregroundColor: AppTheme.danger, side: const BorderSide(color: AppTheme.border)),
          onPressed: _saving ? null : _remove,
          child: Text(d.id == null ? 'Discard' : 'Remove family'),
        ),
        ElevatedButton.icon(
          icon: _saving
              ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
              : const Icon(Icons.check, size: 18),
          label: Text(_saving ? 'Saving…' : 'Save family'),
          onPressed: _saving ? null : _save,
        ),
      ]),
    ]);

    final card = Container(
      decoration: box,
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 18),
      child: content,
    );
    return scroll ? SingleChildScrollView(child: card) : card;
  }

  Widget _valueEditor(_Draft d, {required bool row}) {
    final list = row ? d.rows : d.cols;
    final label = row
        ? 'Rows (${d.rowsLabel.text.trim().isEmpty ? 'Size' : d.rowsLabel.text.trim()})'
        : 'Columns (${d.colsLabel.text.trim().isEmpty ? 'Type' : d.colsLabel.text.trim()})';
    final ctrl = row ? _rowAddCtrl : _colAddCtrl;
    Widget arrow(IconData icon, String tip, VoidCallback? onTap) => InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: Tooltip(
            message: tip,
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Icon(icon, size: 15, color: onTap == null ? AppTheme.border : AppTheme.textSecondary),
            ),
          ),
        );
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(label, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
      const SizedBox(height: 6),
      Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
        for (var i = 0; i < list.length; i++)
          Container(
            padding: const EdgeInsets.fromLTRB(4, 2, 2, 2),
            decoration: BoxDecoration(
              color: AppTheme.background,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: AppTheme.border),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              arrow(row ? Icons.keyboard_arrow_up : Icons.chevron_left, 'Move earlier',
                  i == 0 ? null : () => _moveValue(list[i], -1, row: row)),
              InkWell(
                onTap: () => _renameValue(list[i], row: row),
                child: Tooltip(
                  message: 'Rename',
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                    child: Text(list[i], style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
                  ),
                ),
              ),
              arrow(row ? Icons.keyboard_arrow_down : Icons.chevron_right, 'Move later',
                  i == list.length - 1 ? null : () => _moveValue(list[i], 1, row: row)),
              arrow(Icons.close, 'Remove', () => _removeValue(list[i], row: row)),
            ]),
          ),
        SizedBox(
          width: 170,
          child: TextField(
            controller: ctrl,
            onSubmitted: (_) => _addValue(row: row),
            decoration: InputDecoration(
              isDense: true,
              hintText: row ? 'Add a row, e.g. 18W' : 'Add a column, e.g. 6500K',
              suffixIcon: IconButton(
                icon: const Icon(Icons.add, size: 18),
                tooltip: 'Add',
                onPressed: () => _addValue(row: row),
              ),
            ),
          ),
        ),
      ]),
    ]);
  }

  Widget _grid(_Draft d) {
    if (d.rows.isEmpty || d.cols.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          color: AppTheme.background,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: AppTheme.border),
        ),
        child: const Text('Add rows and columns to see the grid.',
            style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
      );
    }
    const labelW = 84.0, cellW = 168.0;
    Widget headCell(String t) => SizedBox(
          width: cellW,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 4),
            child: Text(t, textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: AppTheme.textPrimary)),
          ),
        );
    Widget cell(String r, String c) {
      final pid = d.cells[_cellKey(r, c)];
      final p = pid == null ? null : _products[pid];
      final filled = pid != null;
      return SizedBox(
        width: cellW,
        child: Padding(
          padding: const EdgeInsets.all(3),
          child: Material(
            color: filled ? Colors.white : AppTheme.background,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
              side: BorderSide(color: filled ? AppTheme.primary.withOpacity(0.35) : AppTheme.border),
            ),
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () => _pickCell(r, c),
              child: Container(
                constraints: const BoxConstraints(minHeight: 48),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                alignment: filled ? Alignment.centerLeft : Alignment.center,
                child: filled
                    ? Text('${p?['name'] ?? pid}',
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11.5, height: 1.3, color: AppTheme.textPrimary))
                    : const Text('–  Not made', style: TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
              ),
            ),
          ),
        ),
      );
    }

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const SizedBox(width: labelW),
          for (final c in d.cols) headCell(c),
        ]),
        for (final r in d.rows)
          Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
            SizedBox(
              width: labelW,
              child: Text(r, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
            ),
            for (final c in d.cols) cell(r, c),
          ]),
      ]),
    );
  }
}

class _PickResult {
  const _PickResult.product(this.productId) : clear = false;
  const _PickResult.clear()
      : productId = null,
        clear = true;
  final String? productId;
  final bool clear;
}

/// Search dialog to choose the product for one grid cell.
class _ProductPicker extends StatefulWidget {
  const _ProductPicker({
    required this.title,
    required this.products,
    required this.families,
    required this.familyId,
    required this.current,
    required this.loose,
    required this.placedHere,
  });

  final String title;
  final Map<String, Map<String, dynamic>> products;
  final Map<String, String> families; // id -> name
  final String? familyId;
  final String? current;
  final List<String> loose;
  final Set<String> placedHere;

  @override
  State<_ProductPicker> createState() => _ProductPickerState();
}

class _ProductPickerState extends State<_ProductPicker> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final words = _search.text.trim().toLowerCase().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    bool match(Map<String, dynamic> p) {
      if (words.isEmpty) return true;
      final hay = '${p['name'] ?? ''} ${p['sku'] ?? ''}'.toLowerCase();
      return words.every(hay.contains);
    }

    final looseSet = widget.loose.toSet();
    final ids = <String>[
      // Products of this family that are not placed come first.
      for (final id in widget.loose)
        if (widget.products[id] != null && match(widget.products[id]!)) id,
    ];
    // With nothing typed, list products that are not in any family yet (type to
    // find any other product).
    for (final p in widget.products.values) {
      final id = '${p['id']}';
      if (looseSet.contains(id)) continue;
      if (p['is_active'] == false && id != widget.current) continue;
      if (words.isEmpty && '${p['spec_family_id'] ?? ''}'.isNotEmpty) continue;
      if (!match(p)) continue;
      ids.add(id);
      if (ids.length >= 60) break;
    }

    String? note(String id) {
      if (id == widget.current) return 'In this cell now';
      if (looseSet.contains(id)) return 'In this family, not placed yet';
      if (widget.placedHere.contains(id)) return 'In another cell of this grid (moves here)';
      final fam = '${widget.products[id]?['spec_family_id'] ?? ''}';
      if (fam.isNotEmpty && fam != widget.familyId) {
        return 'In ${widget.families[fam] ?? 'another family'} (moves to this one when you save)';
      }
      return null;
    }

    return AlertDialog(
      title: Text(widget.title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
      content: SizedBox(
        width: 520,
        height: 460,
        child: Column(children: [
          TextField(
            controller: _search,
            autofocus: true,
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(
              isDense: true,
              hintText: 'Search product name or SKU',
              prefixIcon: Icon(Icons.search),
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: ids.isEmpty
                ? Center(
                    child: Text(
                      words.isEmpty ? 'No unplaced products here. Type to search all products.' : 'No products match.',
                      style: const TextStyle(color: AppTheme.textSecondary),
                    ),
                  )
                : ListView.builder(
                    itemCount: ids.length,
                    itemBuilder: (_, i) {
                      final id = ids[i];
                      final p = widget.products[id]!;
                      final n = note(id);
                      final sku = '${p['sku'] ?? ''}'.trim();
                      return ListTile(
                        dense: true,
                        selected: id == widget.current,
                        title: Text('${p['name'] ?? id}', style: const TextStyle(fontSize: 13)),
                        subtitle: (sku.isEmpty && n == null)
                            ? null
                            : Text([if (sku.isNotEmpty) sku, if (n != null) n].join('  ·  '),
                                style: const TextStyle(fontSize: 11)),
                        trailing: id == widget.current ? const Icon(Icons.check, size: 18, color: AppTheme.success) : null,
                        onTap: () => Navigator.pop(context, _PickResult.product(id)),
                      );
                    },
                  ),
          ),
        ]),
      ),
      actions: [
        if (widget.current != null)
          TextButton(
            style: TextButton.styleFrom(foregroundColor: AppTheme.danger),
            onPressed: () => Navigator.pop(context, const _PickResult.clear()),
            child: const Text('Clear cell (not made)'),
          ),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      ],
    );
  }
}
