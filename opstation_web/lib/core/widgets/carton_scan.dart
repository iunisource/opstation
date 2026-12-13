import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../theme/app_theme.dart';
import 'scan_bar.dart' show ScanOutcome;

/// One carton noted on a delivery order or transfer while scanning.
/// 'whole' = the entire carton goes; 'opened' = the carton was opened and loose pieces taken.
class CartonMark {
  final String carton, productId, productName;
  final int pieces;
  String action;
  int taken;
  CartonMark(this.carton, this.productId, this.productName, this.pieces, {this.action = 'whole', this.taken = 0});
  Map<String, dynamic> toJson() => {'carton': carton, 'action': action, if (action == 'opened') 'taken': taken};
}

/// Carton labels while scanning a Delivery Order or a Stock Transfer.
///
///   • Scanning a carton label adds the whole carton straight away (no click) and the next scan carries on.
///   • "It is opened" turns it into loose pieces: scan the pieces, or type how many.
///   • Nothing touches the carton until the document is saved/dispatched: the screen then sends [marks] to
///     the database (carton_apply_marks).
///   • A scan that is not a carton label is not handled here: the screen scans it as it always did.
class CartonScanController extends ChangeNotifier {
  static final _label = RegExp(r'^C-\d{4}-\d{3,}$', caseSensitive: false);
  static bool looksLikeCarton(String code) => _label.hasMatch(code.trim());

  /// Add [qty] of a product to the document; returns how much was actually added (0 = refused).
  Future<double> Function(String productId, double qty)? add;
  /// Take [qty] of a product off the document again.
  Future<void> Function(String productId, double qty)? remove;
  /// Null when the product may be added, otherwise the reason it may not (e.g. not on this order).
  String? Function(String productId)? refuse;

  final List<CartonMark> marks = [];
  CartonMark? lastWhole;   // just added whole: the "it is opened" strip
  CartonMark? open;        // opened, collecting loose pieces
  bool busy = false;

  static SupabaseClient get _db => Supabase.instance.client;

  /// What a carton label is, or null if it is not known.
  static Future<Map<String, dynamic>?> info(String orgId, String code) async {
    final r = await _db.rpc('carton_scan_info', params: {'p_org': orgId, 'p_code': code.trim()});
    final m = r is Map ? Map<String, dynamic>.from(r) : <String, dynamic>{};
    return m['found'] == true ? m : null;
  }

  Future<ScanOutcome> scan(String orgId, String code, {String? docId}) async {
    final c = code.trim().toUpperCase();
    Map<String, dynamic>? i;
    try {
      i = await info(orgId, c);
    } catch (e) {
      return ScanOutcome(false, 'Could not read carton $c');
    }
    if (i == null) return ScanOutcome(false, 'Carton label $c is not known');
    final no = '${i['carton_no']}';
    final status = '${i['status']}';
    final doc = '${i['out_doc_number'] ?? ''}';
    if (marks.any((m) => m.carton == no)) return ScanOutcome(false, '$no is already on this document');
    if (status == 'void') return ScanOutcome(false, '$no was cancelled. Use the item barcode or another carton');
    if (status == 'dispatched') return ScanOutcome(false, '$no already went out${doc.isEmpty ? '' : ' on $doc'}');
    if (status == 'opened') return ScanOutcome(false, '$no is already opened. Scan its pieces loose');
    if (i['out_doc_id'] != null && i['out_doc_id'] != docId) {
      return ScanOutcome(false, '$no is already on ${doc.isEmpty ? 'another transfer' : doc}');
    }
    final pid = '${i['product_id']}';
    final name = '${i['product_name'] ?? ''}';
    final pieces = (i['qty'] as num?)?.toInt() ?? 0;
    final why = refuse?.call(pid);
    if (why != null) return ScanOutcome(false, '$no is $name: $why');
    if (pieces < 1) return ScanOutcome(false, '$no has no pack size on its label');
    final added = await (add?.call(pid, pieces.toDouble()) ?? Future.value(0.0));
    if (added <= 0) return ScanOutcome(false, '$no ($name): nothing can be added right now');
    if (added < pieces) {
      await remove?.call(pid, added);
      return ScanOutcome(false, '$no holds $pieces but only ${added.toStringAsFixed(0)} fit here. Scan its pieces loose instead');
    }
    final mark = CartonMark(no, pid, name, pieces);
    marks.add(mark);
    lastWhole = mark;
    open = null;
    notifyListeners();
    return ScanOutcome(true, '$no added: whole carton +$pieces');
  }

  /// "It is opened": take the pieces loose instead.
  Future<void> wasOpened() async {
    final m = lastWhole;
    if (m == null) return;
    busy = true; notifyListeners();
    await remove?.call(m.productId, m.pieces.toDouble());
    m.action = 'opened';
    m.taken = 0;
    open = m;
    lastWhole = null;
    busy = false;
    notifyListeners();
  }

  /// Any other scan: the strip has done its job.
  void otherScan() { if (lastWhole != null) { lastWhole = null; notifyListeners(); } }

  /// A loose piece of [productId] was added to the document by scanning.
  void loosePiece(String productId, double qty) {
    final o = open;
    if (o == null || o.productId != productId) return;
    o.taken = (o.taken + qty.round()).clamp(0, o.pieces);
    notifyListeners();
  }

  Future<String?> addTyped(int n) async {
    final o = open;
    if (o == null || n <= 0) return null;
    final room = o.pieces - o.taken;
    if (room <= 0) return 'All ${o.pieces} pieces of ${o.carton} are already taken';
    final want = n > room ? room : n;
    final got = await (add?.call(o.productId, want.toDouble()) ?? Future.value(0.0));
    if (got <= 0) return 'Nothing could be added';
    o.taken += got.round();
    notifyListeners();
    return null;
  }

  void doneOpen() { open = null; notifyListeners(); }

  void reset() { marks.clear(); lastWhole = null; open = null; notifyListeners(); }

  List<Map<String, dynamic>> get json => [for (final m in marks) m.toJson()];

  /// Send the marks to the database for a saved document. Returns an error text, or null.
  Future<String?> apply(String orgId, String docType, String docId, String docNumber, {String? toBranch}) async {
    if (marks.isEmpty) return null;
    try {
      await _db.rpc('carton_apply_marks', params: {
        'p_org': orgId, 'p_doc_type': docType, 'p_doc_id': docId, 'p_doc_number': docNumber,
        'p_marks': json, 'p_to_branch': toBranch,
      });
      marks.clear(); lastWhole = null; open = null;
      notifyListeners();
      return null;
    } catch (_) {
      return 'Saved, but the carton labels were not marked. Check them in Batch Tracking.';
    }
  }
}

/// The strip + opened panel + carton list. Put it right under the scan bar.
class CartonScanPanel extends StatefulWidget {
  final CartonScanController controller;
  const CartonScanPanel({super.key, required this.controller});
  @override
  State<CartonScanPanel> createState() => _CartonScanPanelState();
}

class _CartonScanPanelState extends State<CartonScanPanel> {
  final _typed = TextEditingController();
  String? _msg;

  CartonScanController get c => widget.controller;

  @override
  void dispose() { _typed.dispose(); super.dispose(); }

  Future<void> _addTyped() async {
    final n = int.tryParse(_typed.text.trim()) ?? 0;
    final err = await c.addTyped(n);
    if (!mounted) return;
    setState(() => _msg = err);
    if (err == null) _typed.clear();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(listenable: c, builder: (context, _) {
      final w = c.lastWhole;
      final o = c.open;
      if (w == null && o == null && c.marks.isEmpty) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (w != null)
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(color: const Color(0xFFECFDF5), borderRadius: BorderRadius.circular(10), border: Border.all(color: const Color(0xFF6EE7B7))),
              child: Wrap(spacing: 12, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                Text('${w.carton} added: whole carton, +${w.pieces}. Keep scanning.', style: const TextStyle(fontSize: 14)),
                OutlinedButton(
                  onPressed: c.busy ? null : c.wasOpened,
                  style: OutlinedButton.styleFrom(foregroundColor: const Color(0xFF92400E), side: const BorderSide(color: Color(0xFFD97706), width: 2)),
                  child: const Text('It is opened: take loose pieces instead', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
                ),
              ]),
            ),
          if (o != null)
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(color: const Color(0xFFFFFBEB), borderRadius: BorderRadius.circular(12), border: Border.all(color: const Color(0xFFD97706), width: 2)),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('CARTON ${o.carton} OPENED', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: Color(0xFFB45309))),
                const SizedBox(height: 4),
                Text('${o.productName}: scan the loose pieces taken, or type how many', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                const SizedBox(height: 8),
                Wrap(spacing: 14, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  Text.rich(TextSpan(children: [
                    TextSpan(text: '${o.taken}', style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w800, color: Color(0xFFB45309))),
                    TextSpan(text: ' of ${o.pieces} taken', style: const TextStyle(fontSize: 15, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
                  ])),
                  Text('${o.pieces - o.taken} stay in stock as loose pieces', style: const TextStyle(fontSize: 13)),
                ]),
                const SizedBox(height: 8),
                Wrap(spacing: 10, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  SizedBox(width: 110, child: TextField(
                    controller: _typed,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: const InputDecoration(isDense: true, labelText: 'Type how many', border: OutlineInputBorder()),
                    onSubmitted: (_) => _addTyped(),
                  )),
                  OutlinedButton(onPressed: _addTyped, child: const Text('Add')),
                  ElevatedButton(
                    onPressed: c.doneOpen,
                    style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFD97706), foregroundColor: Colors.white),
                    child: const Text('Done with this carton'),
                  ),
                ]),
                if (_msg != null) Padding(padding: const EdgeInsets.only(top: 6), child: Text(_msg!, style: const TextStyle(color: AppTheme.danger, fontSize: 12.5))),
                const Padding(padding: EdgeInsets.only(top: 6),
                    child: Text('Scan the pieces with the scan box above, type the number taken, or mix both. The carton is marked opened when this is saved.',
                        style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
              ]),
            ),
          if (c.marks.isNotEmpty)
            Wrap(spacing: 8, runSpacing: 6, children: [
              for (final m in c.marks)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                      color: m.action == 'opened' ? const Color(0xFFFEF3C7) : const Color(0xFFDCFCE7), borderRadius: BorderRadius.circular(999)),
                  child: Text(
                      m.action == 'opened' ? '${m.carton} opened, ${m.taken} pcs taken' : '${m.carton} whole, ${m.pieces} pcs',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700,
                          color: m.action == 'opened' ? const Color(0xFF92400E) : const Color(0xFF166534))),
                ),
            ]),
        ]),
      );
    });
  }
}
