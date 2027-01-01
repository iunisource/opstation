import 'dart:convert';
import 'package:crypto/crypto.dart' as crypto;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/layout/main_layout.dart' show selectedBranchProvider;
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';
import '../../auth/auth_controller.dart';
import '../services/import_matcher.dart';
import '../services/voucher_prefix.dart';

/// Sales → Import from PDF.
///
/// PDFs are read by the `pdf-extract` server function into documents (customer, number, date, lines).
/// Each customer and product is then matched to the organisation's own, here, with the matcher in
/// import_matcher.dart. Anything that is not an exact or remembered match waits for the user to
/// confirm it. Only then does a draft Sales Order get created. Nothing is posted.
class ErpPdfImportScreen extends ConsumerStatefulWidget {
  const ErpPdfImportScreen({super.key});
  @override
  ConsumerState<ErpPdfImportScreen> createState() => _ErpPdfImportScreenState();
}

const _kGreenBg = Color(0xFFDCFCE7), _kGreenFg = Color(0xFF166534);
const _kAmberBg = Color(0xFFFEF3C7), _kAmberFg = Color(0xFF92400E);
const _kRedBg = Color(0xFFFEE2E2), _kRedFg = Color(0xFF991B1B);
const _kGreyBg = Color(0xFFF1F5F9), _kGreyFg = Color(0xFF475569);

/// Document types that become a Sales Order. The rest are read but not created yet.
const _kSupported = {'delivery_report', 'delivery_challan', 'sales_order', 'invoice'};

const _kTypeLabel = {
  'delivery_report': 'Delivery report',
  'delivery_challan': 'Delivery challan',
  'sales_order': 'Sales order',
  'purchase_order': 'Purchase order',
  'invoice': 'Invoice',
  'receipt': 'Receipt',
  'other': 'Other document',
};

class _Line {
  _Line({required this.text, this.code, this.qty, this.unit, this.rate})
      : qtyCtl = TextEditingController(text: qty == null ? '' : _plain(qty));
  final String text;
  final String? code;
  double? qty;
  final String? unit;
  final double? rate;
  final TextEditingController qtyCtl;
  MatchKind kind = MatchKind.none;
  List<MatchCandidate> cands = [];
  String? productId;
  String? uomId;
  bool confirmed = false; // the user confirmed a suggested / picked match
  bool manual = false; // the user chose it (not found by the matcher)
  bool skip = false;
  bool remember = true;

  bool get auto => kind == MatchKind.exact || kind == MatchKind.alias;
  bool get ready => skip || (productId != null && (qty ?? 0) > 0 && (auto || confirmed));
}

class _Doc {
  _Doc({required this.id, required this.fileName, required this.hash, required this.raw});
  final String id;
  final String fileName;
  final String hash;
  final Map<String, dynamic> raw;
  String docType = 'other';
  String? docNo;
  DateTime? docDate;
  String customerText = '';
  String? customerExtra;
  double confidence = 1;
  List<String> issues = [];
  String? notes;
  String? custId;
  MatchKind custKind = MatchKind.none;
  List<MatchCandidate> custCands = [];
  bool custConfirmed = false;
  bool custManual = false;
  List<_Line> lines = [];
  String? dupNote; // this file was imported before
  String status = 'ready'; // ready | creating | created | skipped
  String? soId;
  String? soNumber;

  bool get supported => _kSupported.contains(docType);
  bool get custAuto => custKind == MatchKind.exact || custKind == MatchKind.alias;
  bool get custReady => custId != null && (custAuto || custConfirmed);
  List<_Line> get active => [for (final l in lines) if (!l.skip) l];
  bool get canCreate => status == 'ready' && supported && custReady && active.isNotEmpty && lines.every((l) => l.ready);
}

String _plain(num v) => v % 1 == 0 ? v.toInt().toString() : v.toString();

class _ErpPdfImportScreenState extends ConsumerState<ErpPdfImportScreen> {
  final _db = Supabase.instance.client;
  bool _loadingMaster = true;
  bool _needsSql = false;
  List<MatchItem> _prodItems = [];
  List<MatchItem> _custItems = [];
  final Map<String, Map<String, dynamic>> _prodById = {};
  List<Map<String, dynamic>> _uoms = [];
  final Map<String, String> _prodAlias = {}; // '<customerId>|<norm>' → product id
  final Map<String, String> _custAlias = {}; // '|<norm>' → customer id
  final List<_Doc> _docs = [];
  final List<String> _reading = [];
  final List<String> _fileErrors = [];
  final _hint = TextEditingController();
  late final String _batchId = 'impb_${DateTime.now().millisecondsSinceEpoch}';
  bool _batchSaved = false;
  bool _createAllBusy = false;

  String? get _orgId => ref.read(currentUserProvider)?.orgId;
  String? get _branchId => ref.read(selectedBranchProvider)?['id'] as String?;

  @override
  void initState() {
    super.initState();
    _loadMaster();
  }

  @override
  void dispose() {
    _hint.dispose();
    for (final d in _docs) {
      for (final l in d.lines) {
        l.qtyCtl.dispose();
      }
    }
    super.dispose();
  }

  void _snack(String m) => ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(m)));

  Future<void> _loadMaster() async {
    final org = _orgId;
    if (org == null) return;
    try {
      final r = await Future.wait<dynamic>([
        _db.from('products').select('id, name, sku, barcode, base_uom_id').eq('org_id', org).eq('is_active', true).order('name').limit(10000),
        _db.from('customers').select('id, shop_name, code').eq('org_id', org).order('shop_name').limit(10000),
        _db.from('uoms').select('id, name, abbreviation').eq('org_id', org),
      ]);
      final prods = [for (final p in r[0] as List) Map<String, dynamic>.from(p as Map)];
      final custs = [for (final c in r[1] as List) Map<String, dynamic>.from(c as Map)];
      _prodItems = [for (final p in prods) MatchItem('${p['id']}', '${p['name'] ?? ''}', sku: p['sku'] as String?, barcode: p['barcode'] as String?)];
      _custItems = [for (final c in custs) MatchItem('${c['id']}', '${c['shop_name'] ?? ''}', code: c['code'] as String?)];
      _prodById
        ..clear()
        ..addAll({for (final p in prods) '${p['id']}': p});
      _uoms = [for (final u in r[2] as List) Map<String, dynamic>.from(u as Map)];
      try {
        final a = await _db.from('import_aliases').select('kind, scope_customer_id, alias_norm, target_id').eq('org_id', org).limit(20000);
        for (final x in a as List) {
          final key = '${x['scope_customer_id'] ?? ''}|${x['alias_norm']}';
          if (x['kind'] == 'product') {
            _prodAlias[key] = '${x['target_id']}';
          } else {
            _custAlias[key] = '${x['target_id']}';
          }
        }
      } catch (_) {
        _needsSql = true; // SQL 498 not run yet
      }
    } catch (e) {
      _snack(friendlyError('Could not load products and customers', e));
    }
    if (mounted) setState(() => _loadingMaster = false);
  }

  // ── reading files ────────────────────────────────────────────────────────
  Future<void> _pickFiles() async {
    final res = await FilePicker.platform.pickFiles(type: FileType.custom, allowedExtensions: ['pdf'], allowMultiple: true, withData: true);
    if (res == null) return;
    final files = [for (final f in res.files) if (f.bytes != null) f];
    // Two at a time: each one is a separate read by the server.
    for (var i = 0; i < files.length; i += 2) {
      await Future.wait([for (final f in files.skip(i).take(2)) _readFile(f.name, f.bytes!)]);
    }
  }

  Future<void> _readFile(String name, List<int> bytes) async {
    final org = _orgId;
    if (org == null) return;
    if (bytes.length > 10 * 1024 * 1024) {
      setState(() => _fileErrors.add('$name: larger than 10 MB. Split it into smaller PDFs.'));
      return;
    }
    setState(() => _reading.add(name));
    try {
      final hash = crypto.sha256.convert(bytes).toString();
      String? dup;
      try {
        final ex = await _db.from('import_docs').select('created_at').eq('org_id', org).eq('file_hash', hash).eq('status', 'created').order('created_at', ascending: false).limit(1);
        if ((ex as List).isNotEmpty) dup = 'This file was already imported on ${DateFormat('d MMM yyyy').format(DateTime.parse('${ex.first['created_at']}').toLocal())}.';
      } catch (_) {}
      final r = await _db.functions.invoke('pdf-extract', body: {
        'orgId': org,
        'fileName': name,
        'pdfBase64': base64Encode(bytes),
        'hint': _hint.text.trim(),
      });
      final data = r.data;
      if (data is! Map || data['documents'] is! List) {
        final msg = data is Map ? '${data['error'] ?? 'Could not be read.'}' : 'Could not be read.';
        setState(() => _fileErrors.add('$name: $msg'));
        return;
      }
      final list = data['documents'] as List;
      if (list.isEmpty) {
        setState(() => _fileErrors.add('$name: no documents found in it.'));
        return;
      }
      var n = 0;
      final built = <_Doc>[];
      for (final raw in list) {
        if (raw is! Map) continue;
        built.add(_buildDoc(name, hash, Map<String, dynamic>.from(raw), n++, dup));
      }
      if (!mounted) return;
      setState(() => _docs.addAll(built));
    } catch (e) {
      if (mounted) setState(() => _fileErrors.add('$name: ${friendlyError('Could not be read', e)}'));
    } finally {
      if (mounted) setState(() => _reading.remove(name));
    }
  }

  double? _num(dynamic v) => v is num ? v.toDouble() : double.tryParse('${v ?? ''}'.replaceAll(',', ''));

  _Doc _buildDoc(String file, String hash, Map<String, dynamic> raw, int index, String? dup) {
    final d = _Doc(id: 'impd_${DateTime.now().millisecondsSinceEpoch}_$index', fileName: file, hash: hash, raw: raw);
    d.docType = _kTypeLabel.containsKey('${raw['doc_type']}') ? '${raw['doc_type']}' : 'other';
    d.docNo = (raw['doc_no'] as String?)?.trim();
    d.docDate = DateTime.tryParse('${raw['doc_date'] ?? ''}');
    d.customerText = ('${raw['customer_name'] ?? ''}').trim();
    d.customerExtra = raw['customer_extra'] as String?;
    d.confidence = _num(raw['confidence']) ?? 1;
    d.issues = [for (final i in (raw['issues'] as List? ?? const [])) '$i'];
    d.notes = raw['notes'] as String?;
    d.dupNote = dup;
    for (final l in (raw['lines'] as List? ?? const [])) {
      if (l is! Map) continue;
      final text = ('${l['text'] ?? ''}').trim();
      if (text.isEmpty || text == '-') continue;
      d.lines.add(_Line(text: text, code: l['code'] as String?, qty: _num(l['qty']), unit: l['unit'] as String?, rate: _num(l['rate'])));
    }
    _matchCustomer(d);
    _matchLines(d);
    return d;
  }

  void _matchCustomer(_Doc d) {
    d.custConfirmed = false;
    d.custManual = false;
    if (d.customerText.isEmpty) {
      d.custKind = MatchKind.none;
      d.custCands = [];
      d.custId = null;
      return;
    }
    final alias = _custAlias['|${normalizeName(d.customerText)}'];
    final r = matchOne(d.customerText, _custItems, aliasId: alias);
    d.custKind = r.kind;
    d.custCands = r.candidates;
    d.custId = (r.kind == MatchKind.exact || r.kind == MatchKind.alias || r.kind == MatchKind.suggested) ? r.best?.id : null;
  }

  void _matchLines(_Doc d) {
    for (final l in d.lines) {
      final alias = _prodAlias['${d.custId ?? ''}|${normalizeName(l.text)}'];
      final r = matchOne(l.text, _prodItems, code: l.code, aliasId: alias);
      l.kind = r.kind;
      l.cands = r.candidates;
      l.confirmed = false;
      l.manual = false;
      l.productId = (r.kind == MatchKind.exact || r.kind == MatchKind.alias || r.kind == MatchKind.suggested) ? r.best?.id : null;
      l.uomId = l.productId == null ? null : _uomFor(l.unit, l.productId!);
    }
  }

  /// The unit printed on the document if it is one of the organisation's units; otherwise the product's own.
  String? _uomFor(String? unit, String productId) {
    final base = _prodById[productId]?['base_uom_id'] as String?;
    final u = normalizeName(unit ?? '');
    if (u.isEmpty) return base;
    for (final m in _uoms) {
      if (normalizeName('${m['abbreviation'] ?? ''}') == u || normalizeName('${m['name'] ?? ''}') == u) return '${m['id']}';
    }
    return base;
  }

  // ── choosing ─────────────────────────────────────────────────────────────
  Future<String?> _searchPick(String title, List<MatchItem> items) {
    return showDialog<String>(
      context: context,
      builder: (ctx) {
        var q = '';
        return StatefulBuilder(builder: (ctx, setD) {
          final tokens = tokensOf(q);
          final shown = <MatchItem>[];
          for (final i in items) {
            if (tokens.every((t) => i.norm.contains(t) || (i.sku ?? '').toLowerCase().contains(t))) shown.add(i);
            if (shown.length >= 60) break;
          }
          return AlertDialog(
            title: Text(title),
            content: SizedBox(
              width: 460,
              height: 420,
              child: Column(children: [
                TextField(autofocus: true, decoration: const InputDecoration(hintText: 'Type to search', prefixIcon: Icon(Icons.search, size: 18)), onChanged: (v) => setD(() => q = v)),
                const SizedBox(height: 8),
                Expanded(
                  child: shown.isEmpty
                      ? const Center(child: Text('No match', style: TextStyle(color: AppTheme.textSecondary)))
                      : ListView(children: [
                          for (final i in shown)
                            ListTile(dense: true, title: Text(i.name), subtitle: (i.sku ?? i.code) == null ? null : Text('${i.sku ?? i.code}'), onTap: () => Navigator.pop(ctx, i.id)),
                        ]),
                ),
              ]),
            ),
            actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel'))],
          );
        });
      },
    );
  }

  Widget _chip(String text, Color bg, Color fg, {IconData? icon}) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(6)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (icon != null) ...[Icon(icon, size: 13, color: fg), const SizedBox(width: 4)],
          Text(text, style: TextStyle(fontSize: 12, color: fg, fontWeight: FontWeight.w600)),
        ]),
      );

  Widget _kindChip(MatchKind k, {required bool confirmed, required bool hasPick}) {
    if (confirmed) return _chip('Confirmed', _kGreenBg, _kGreenFg, icon: Icons.check);
    switch (k) {
      case MatchKind.exact:
        return _chip('Exact', _kGreenBg, _kGreenFg, icon: Icons.check);
      case MatchKind.alias:
        return _chip('Remembered', _kGreenBg, _kGreenFg, icon: Icons.check);
      case MatchKind.suggested:
        return _chip('Check', _kAmberBg, _kAmberFg, icon: Icons.help_outline);
      case MatchKind.ambiguous:
        return _chip('Choose', _kAmberBg, _kAmberFg, icon: Icons.alt_route);
      case MatchKind.none:
        return _chip('No match', _kRedBg, _kRedFg, icon: Icons.close);
    }
  }

  /// The product / customer picker: the close matches, then "Search all".
  Widget _picker({
    required String? selectedId,
    required List<MatchCandidate> cands,
    required List<MatchItem> all,
    required String searchTitle,
    required void Function(String id) onPick,
  }) {
    String? nameOf(String? id) {
      if (id == null) return null;
      for (final c in cands) {
        if (c.id == id) return c.name;
      }
      for (final i in all) {
        if (i.id == id) return i.name;
      }
      return null;
    }

    final name = nameOf(selectedId);
    return PopupMenuButton<String>(
      tooltip: 'Choose',
      onSelected: (v) async {
        if (v == '__search') {
          final id = await _searchPick(searchTitle, all);
          if (id != null) onPick(id);
        } else {
          onPick(v);
        }
      },
      itemBuilder: (_) => [
        for (final c in cands)
          PopupMenuItem(value: c.id, child: Text('${c.name}  ·  ${(c.score * 100).round()}%', style: const TextStyle(fontSize: 13))),
        const PopupMenuItem(value: '__search', child: Text('Search all…', style: TextStyle(fontSize: 13))),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(border: Border.all(color: AppTheme.border), borderRadius: BorderRadius.circular(8)),
        child: Row(children: [
          Expanded(child: Text(name ?? 'Choose…', overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: name == null ? AppTheme.textSecondary : AppTheme.textPrimary))),
          const Icon(Icons.arrow_drop_down, size: 18),
        ]),
      ),
    );
  }

  // ── creating ─────────────────────────────────────────────────────────────
  Future<bool> _confirmDialog(String title, String body, String yes) async {
    final r = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')), ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: Text(yes))],
      ),
    );
    return r == true;
  }

  Future<void> _create(_Doc d, {bool ask = true}) async {
    final org = _orgId;
    final branch = _branchId;
    final me = ref.read(currentUserProvider);
    if (org == null || me == null) return;
    if (branch == null) {
      _snack('Select a branch first (top right).');
      return;
    }
    if (!d.canCreate) return;
    final notes = <String>[];
    if (d.dupNote != null) notes.add(d.dupNote!);
    if (d.docNo != null && d.docNo!.isNotEmpty && d.custId != null) {
      try {
        final ex = await _db.from('import_docs').select('created_at').eq('org_id', org).eq('customer_id', d.custId!).eq('doc_no', d.docNo!).eq('status', 'created').limit(1);
        if ((ex as List).isNotEmpty) notes.add('Document ${d.docNo} for this customer was already imported.');
      } catch (_) {}
    }
    if (notes.isNotEmpty && ask) {
      final ok = await _confirmDialog('Possible duplicate', '${notes.join('\n')}\n\nCreate another draft Sales Order anyway?', 'Create anyway');
      if (!ok) return;
    }
    setState(() => d.status = 'creating');
    String? soId;
    try {
      if (!_batchSaved) {
        await _db.from('import_batches').insert({'id': _batchId, 'org_id': org, 'branch_id': branch, 'created_by': me.id, 'note': _hint.text.trim().isEmpty ? null : _hint.text.trim()});
        _batchSaved = true;
      }
      final year = DateTime.now().year;
      final voucher = await VoucherPrefix.apply(org, await _db.rpc('next_voucher_number', params: {'p_org_id': org, 'p_branch_id': branch, 'p_type': 'SO', 'p_year': year}), type: 'SO', year: year);
      soId = 'so_${DateTime.now().millisecondsSinceEpoch}';
      final remarks = [
        'Imported from PDF: ${d.fileName}',
        if (d.docNo != null && d.docNo!.isNotEmpty) 'Document no. ${d.docNo}',
        if (d.docDate != null) 'Document date ${DateFormat('d MMM yyyy').format(d.docDate!)}',
        if (d.notes != null && d.notes!.trim().isNotEmpty) d.notes!.trim(),
      ].join(' · ');
      await _db.from('sales_orders').insert({
        'id': soId,
        'org_id': org,
        'branch_id': branch,
        'voucher_number': voucher,
        'voucher_date': DateFormat('yyyy-MM-dd').format(DateTime.now()),
        'status': 'draft',
        'is_locked': false,
        'created_by': me.id,
        'customer_id': d.custId,
        'remarks': remarks,
      });
      final stamp = DateTime.now().millisecondsSinceEpoch;
      var k = 0;
      final items = <Map<String, dynamic>>[];
      for (final l in d.active) {
        items.add({
          'id': 'soi_${stamp}_${k++}',
          'sales_order_id': soId,
          'product_id': l.productId,
          'uom_id': l.uomId ?? _prodById[l.productId]?['base_uom_id'],
          'quantity': l.qty,
          'unit_price': 0,
          'discount': 0,
          'qty_delivered': 0,
        });
      }
      await _db.from('sales_order_items').insert(items);
      try {
        await _db.from('voucher_audit_log').insert({
          'org_id': org,
          'voucher_type': 'SO',
          'voucher_id': soId,
          'action': 'created',
          'details': 'Created from PDF import (${d.fileName}), ${items.length} line(s)',
          'performed_by': me.id,
        });
      } catch (_) {}
      await _db.from('import_docs').insert({
        'id': d.id,
        'batch_id': _batchId,
        'org_id': org,
        'file_name': d.fileName,
        'file_hash': d.hash,
        'doc_type': d.docType,
        'doc_no': d.docNo,
        'doc_date': d.docDate == null ? null : DateFormat('yyyy-MM-dd').format(d.docDate!),
        'customer_text': d.customerText,
        'customer_id': d.custId,
        'status': 'created',
        'so_id': soId,
        'extracted': d.raw,
        'created_by': me.id,
      });
      await _rememberChoices(d);
      if (!mounted) return;
      setState(() {
        d.status = 'created';
        d.soId = soId;
        d.soNumber = '$voucher';
      });
    } catch (e) {
      // Nothing half-made: remove the order if its lines did not go in.
      if (soId != null) {
        try {
          await _db.from('sales_order_items').delete().eq('sales_order_id', soId);
          await _db.from('sales_orders').delete().eq('id', soId);
        } catch (_) {}
      }
      if (mounted) {
        setState(() => d.status = 'ready');
        _snack(friendlyError('That did not save', e));
      }
    }
  }

  /// Remember what the user confirmed, so the same wording matches by itself next time.
  Future<void> _rememberChoices(_Doc d) async {
    final org = _orgId;
    final me = ref.read(currentUserProvider);
    if (org == null) return;
    final rows = <Map<String, dynamic>>[];
    final now = DateTime.now().toUtc().toIso8601String();
    var i = 0;
    String id() => 'ima_${DateTime.now().millisecondsSinceEpoch}_${i++}';
    if ((d.custManual || d.custConfirmed) && !d.custAuto && d.custId != null && d.customerText.isNotEmpty) {
      final norm = normalizeName(d.customerText);
      if (norm.isNotEmpty) {
        rows.add({'id': id(), 'org_id': org, 'kind': 'customer', 'scope_customer_id': '', 'alias_norm': norm, 'target_id': d.custId, 'created_by': me?.id, 'last_used_at': now});
        _custAlias['|$norm'] = d.custId!;
      }
    }
    for (final l in d.active) {
      if (l.auto || !(l.confirmed || l.manual) || !l.remember || l.productId == null) continue;
      final norm = normalizeName(l.text);
      if (norm.isEmpty) continue;
      rows.add({'id': id(), 'org_id': org, 'kind': 'product', 'scope_customer_id': d.custId ?? '', 'alias_norm': norm, 'target_id': l.productId, 'created_by': me?.id, 'last_used_at': now});
      _prodAlias['${d.custId ?? ''}|$norm'] = l.productId!;
    }
    if (rows.isEmpty) return;
    try {
      await _db.from('import_aliases').upsert(rows, onConflict: 'org_id,kind,scope_customer_id,alias_norm');
    } catch (_) {} // the order is made; remembering is a convenience
  }

  Future<void> _createAllReady() async {
    final ready = [for (final d in _docs) if (d.canCreate) d];
    if (ready.isEmpty) return;
    final dups = ready.where((d) => d.dupNote != null).length;
    final ok = await _confirmDialog(
      'Create ${ready.length} draft Sales Order${ready.length == 1 ? '' : 's'}?',
      'Each document that is fully matched becomes its own draft Sales Order. Nothing is posted.${dups > 0 ? '\n\n$dups of them come from a file that was imported before.' : ''}',
      'Create',
    );
    if (!ok) return;
    setState(() => _createAllBusy = true);
    for (final d in ready) {
      await _create(d, ask: false);
    }
    if (mounted) setState(() => _createAllBusy = false);
  }

  // ── UI ───────────────────────────────────────────────────────────────────
  Widget _docCard(_Doc d) {
    final created = d.status == 'created';
    final skipped = d.status == 'skipped';
    final readyLines = d.lines.where((l) => l.ready).length;
    final unsure = d.confidence < 0.7;
    return Card(
      elevation: 0,
      margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: const BorderSide(color: AppTheme.border)),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
            const Icon(Icons.picture_as_pdf_outlined, size: 18, color: AppTheme.textSecondary),
            Text(d.fileName, style: const TextStyle(fontWeight: FontWeight.w700)),
            _chip(_kTypeLabel[d.docType] ?? 'Document', _kGreyBg, _kGreyFg),
            if (d.docNo != null && d.docNo!.isNotEmpty) Text('No. ${d.docNo}', style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
            if (d.docDate != null) Text(DateFormat('d MMM yyyy').format(d.docDate!), style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
            if (unsure) _chip('Hard to read', _kAmberBg, _kAmberFg, icon: Icons.visibility_outlined),
            if (d.dupNote != null) Tooltip(message: d.dupNote!, child: _chip('Imported before', _kAmberBg, _kAmberFg, icon: Icons.content_copy)),
            if (!d.supported) _chip('Not supported yet', _kGreyBg, _kGreyFg),
            if (created) _chip('Draft ${d.soNumber ?? ''} created', _kGreenBg, _kGreenFg, icon: Icons.check),
            if (skipped) _chip('Skipped', _kGreyBg, _kGreyFg),
          ]),
          if (d.issues.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text('Reader notes: ${d.issues.join(' · ')}', style: const TextStyle(fontSize: 12, color: _kAmberFg)),
          ],
          if (!created && !skipped) ...[
            const SizedBox(height: 10),
            Row(children: [
              SizedBox(width: 130, child: Text('Customer in PDF', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
              Expanded(child: Text(d.customerText.isEmpty ? '(none printed)' : d.customerText, style: const TextStyle(fontWeight: FontWeight.w600))),
            ]),
            const SizedBox(height: 6),
            Row(children: [
              const SizedBox(width: 130, child: Text('Matched to', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
              _kindChip(d.custKind, confirmed: d.custConfirmed, hasPick: d.custId != null),
              const SizedBox(width: 8),
              Expanded(
                child: _picker(
                  selectedId: d.custId,
                  cands: d.custCands,
                  all: _custItems,
                  searchTitle: 'Choose customer',
                  onPick: (id) => setState(() {
                    d.custId = id;
                    d.custManual = true;
                    d.custConfirmed = true;
                    _matchLines(d); // product wording remembered for this customer may now apply
                  }),
                ),
              ),
              if (d.custKind == MatchKind.suggested && !d.custConfirmed && d.custId != null)
                IconButton(tooltip: 'Confirm customer', icon: const Icon(Icons.check_circle_outline, color: _kGreenFg), onPressed: () => setState(() => d.custConfirmed = true)),
            ]),
            const SizedBox(height: 12),
            const Divider(height: 1),
            if (d.lines.isEmpty)
              const Padding(padding: EdgeInsets.symmetric(vertical: 14), child: Text('No product lines were found in this document.', style: TextStyle(color: AppTheme.textSecondary))),
            for (final l in d.lines) _lineRow(d, l),
            const Divider(height: 1),
            const SizedBox(height: 10),
            Row(children: [
              Expanded(child: Text(d.lines.isEmpty ? '' : '$readyLines of ${d.lines.length} lines ready${d.custReady ? '' : ' · confirm the customer'}', style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary))),
              TextButton(onPressed: d.status == 'creating' ? null : () => setState(() => d.status = 'skipped'), child: const Text('Skip document')),
              const SizedBox(width: 8),
              ElevatedButton.icon(
                onPressed: d.status == 'creating'
                    ? null
                    : () {
                        if (!d.supported) {
                          _snack('${_kTypeLabel[d.docType] ?? 'This document'} is not supported yet. Only sales documents become a Sales Order.');
                        } else if (!d.canCreate) {
                          _snack(d.custReady ? 'Every line needs a product and a quantity, or skip it.' : 'Confirm the customer first.');
                        } else {
                          _create(d);
                        }
                      },
                icon: d.status == 'creating' ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.note_add_outlined, size: 16),
                label: const Text('Create draft Sales Order'),
              ),
            ]),
          ],
          if (created && d.soId != null) ...[
            const SizedBox(height: 8),
            Align(alignment: Alignment.centerLeft, child: OutlinedButton.icon(onPressed: () => context.go('/erp/sales?focus=${d.soId}'), icon: const Icon(Icons.open_in_new, size: 15), label: const Text('Open the Sales Order'))),
          ],
        ]),
      ),
    );
  }

  Widget _lineRow(_Doc d, _Line l) {
    final prod = l.productId == null ? null : _prodById[l.productId];
    return Opacity(
      opacity: l.skip ? 0.45 : 1,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            flex: 5,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(l.text, style: TextStyle(fontSize: 13.5, decoration: l.skip ? TextDecoration.lineThrough : null)),
              if ((l.code ?? '').isNotEmpty || l.rate != null)
                Text([if ((l.code ?? '').isNotEmpty) 'Code ${l.code}', if (l.rate != null) 'PDF rate ${_plain(l.rate!)} (not applied)'].join(' · '), style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
            ]),
          ),
          const SizedBox(width: 10),
          Expanded(
            flex: 6,
            child: l.skip
                ? const Text('Skipped', style: TextStyle(fontSize: 13, color: AppTheme.textSecondary))
                : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      _kindChip(l.kind, confirmed: l.confirmed, hasPick: l.productId != null),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _picker(
                          selectedId: l.productId,
                          cands: l.cands,
                          all: _prodItems,
                          searchTitle: 'Choose product',
                          onPick: (id) => setState(() {
                            l.productId = id;
                            l.uomId = _uomFor(l.unit, id);
                            l.manual = !l.cands.any((c) => c.id == id) || l.kind == MatchKind.ambiguous || l.kind == MatchKind.none;
                            l.confirmed = true;
                          }),
                        ),
                      ),
                      if (l.kind == MatchKind.suggested && !l.confirmed && l.productId != null)
                        IconButton(tooltip: 'Confirm product', icon: const Icon(Icons.check_circle_outline, color: _kGreenFg), onPressed: () => setState(() => l.confirmed = true)),
                    ]),
                    if (!l.auto && l.productId != null)
                      Row(children: [
                        SizedBox(
                          height: 28,
                          child: Checkbox(value: l.remember, visualDensity: VisualDensity.compact, onChanged: (v) => setState(() => l.remember = v ?? true)),
                        ),
                        Text('Remember for this customer', style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
                      ]),
                  ]),
          ),
          const SizedBox(width: 10),
          SizedBox(
            width: 70,
            child: TextField(
              controller: l.qtyCtl,
              enabled: !l.skip,
              textAlign: TextAlign.right,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(isDense: true, labelText: 'Qty', border: OutlineInputBorder()),
              onChanged: (v) => setState(() => l.qty = double.tryParse(v.trim())),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 92,
            child: l.skip || prod == null
                ? Text(l.unit ?? '', style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary))
                : DropdownButton<String>(
                    isExpanded: true,
                    isDense: true,
                    value: _uoms.any((u) => u['id'] == l.uomId) ? l.uomId : null,
                    hint: Text(l.unit ?? 'Unit', style: const TextStyle(fontSize: 12.5)),
                    items: [for (final u in _uoms) DropdownMenuItem(value: '${u['id']}', child: Text('${u['abbreviation'] ?? u['name']}', style: const TextStyle(fontSize: 12.5)))],
                    onChanged: (v) => setState(() => l.uomId = v),
                  ),
          ),
          IconButton(
            tooltip: l.skip ? 'Include this line' : 'Skip this line',
            icon: Icon(l.skip ? Icons.undo : Icons.remove_circle_outline, size: 18, color: AppTheme.textSecondary),
            onPressed: () => setState(() => l.skip = !l.skip),
          ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final readyDocs = _docs.where((d) => d.canCreate).length;
    final open = _docs.where((d) => d.status == 'ready' || d.status == 'creating').length;
    final branchName = ref.watch(selectedBranchProvider)?['name'] as String?;
    return Container(
      color: AppTheme.background,
      padding: EdgeInsets.all(MediaQuery.of(context).size.width < 700 ? 12 : 28),
      child: _loadingMaster
          ? const Center(child: CircularProgressIndicator())
          : ListView(children: [
              const Text('Import from PDF', style: TextStyle(fontSize: 28, fontWeight: FontWeight.w800)),
              const SizedBox(height: 4),
              const Text('Add PDFs of delivered goods. Customers and products are matched to yours, you confirm anything unsure, and draft Sales Orders are created. Nothing is posted.', style: TextStyle(color: AppTheme.textSecondary)),
              const SizedBox(height: 16),
              if (_needsSql)
                Container(
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: _kAmberBg, borderRadius: BorderRadius.circular(8)),
                  child: const Text('The import tables are not set up yet (run SQL 498). Reading works, but creating and remembering matches will not.', style: TextStyle(color: _kAmberFg, fontSize: 13)),
                ),
              Wrap(spacing: 12, runSpacing: 10, crossAxisAlignment: WrapCrossAlignment.center, children: [
                ElevatedButton.icon(onPressed: _reading.length >= 4 ? null : _pickFiles, icon: const Icon(Icons.upload_file, size: 18), label: const Text('Add PDFs')),
                SizedBox(
                  width: 420,
                  child: TextField(
                    controller: _hint,
                    decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), labelText: 'Notes about these files (optional)', hintText: 'e.g. Quantities are in cartons. Names are in the second column.'),
                  ),
                ),
                Text('Branch: ${branchName ?? 'none selected'}', style: TextStyle(fontSize: 12.5, color: branchName == null ? _kRedFg : AppTheme.textSecondary)),
              ]),
              const SizedBox(height: 12),
              for (final n in _reading)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(children: [
                    const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                    const SizedBox(width: 10),
                    Text('Reading $n…', style: const TextStyle(color: AppTheme.textSecondary)),
                  ]),
                ),
              for (final e in _fileErrors)
                Container(
                  margin: const EdgeInsets.only(bottom: 6),
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(color: _kRedBg, borderRadius: BorderRadius.circular(8)),
                  child: Row(children: [
                    Expanded(child: Text(e, style: const TextStyle(color: _kRedFg, fontSize: 13))),
                    IconButton(visualDensity: VisualDensity.compact, icon: const Icon(Icons.close, size: 16, color: _kRedFg), onPressed: () => setState(() => _fileErrors.remove(e))),
                  ]),
                ),
              if (_docs.isNotEmpty) ...[
                const SizedBox(height: 8),
                Row(children: [
                  Expanded(child: Text('${_docs.length} document${_docs.length == 1 ? '' : 's'} · $open to review · $readyDocs ready to create', style: const TextStyle(fontWeight: FontWeight.w600))),
                  OutlinedButton.icon(
                    onPressed: readyDocs == 0 || _createAllBusy ? null : _createAllReady,
                    icon: _createAllBusy ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.done_all, size: 16),
                    label: Text('Create all ready ($readyDocs)'),
                  ),
                ]),
                const SizedBox(height: 10),
              ],
              for (final d in _docs) _docCard(d),
              if (_docs.isEmpty && _reading.isEmpty && _fileErrors.isEmpty)
                const Padding(
                  padding: EdgeInsets.only(top: 60),
                  child: Center(child: Text('No PDFs yet. Add one or more to start.', style: TextStyle(color: AppTheme.textSecondary))),
                ),
            ]),
    );
  }
}
