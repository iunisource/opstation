import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/printing/label_printer.dart';
import '../../../core/printing/label_templates.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';

/// One received GRN line, as the labels window needs it.
class GrnLabelLine {
  final String productId;
  final String name;
  final String? code; // barcode, else SKU
  final String? batch;
  final int received; // whole pieces received
  final int packSize; // pieces per carton, 0 = not set
  const GrnLabelLine({required this.productId, required this.name, this.code, this.batch,
      required this.received, required this.packSize});
}

/// Print labels for the items of a received GRN: numbered carton labels (master packs) or
/// plain product labels (individual pieces). Printing itself is the Label Printing screen's dialog.
class GrnLabels {
  static void _snack(BuildContext c, String m) {
    if (!c.mounted) return;
    ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating));
  }

  static Future<void> show(BuildContext context, {
    required String orgId,
    required String? branchId,
    required String voucherNo,
    required DateTime voucherDate,
    required String supplier,
    required List<GrnLabelLine> lines,
  }) async {
    final lns = lines.where((l) => l.received > 0).toList();
    if (lns.isEmpty) { _snack(context, 'Nothing was received on this GRN, so there is nothing to label.'); return; }
    final res = await showDialog<_Plan>(
      context: context,
      builder: (_) => _GrnLabelsDialog(voucherNo: voucherNo, supplier: supplier, date: voucherDate, lines: lns, hasBranch: branchId != null),
    );
    if (res == null || !context.mounted) return;
    if (res.cartons) {
      await _printCartons(context, orgId, branchId, voucherDate, res);
    } else {
      await _printPieces(context, voucherDate, res);
    }
  }

  static Future<void> _printPieces(BuildContext context, DateTime date, _Plan plan) async {
    final dateStr = DateFormat('dd/MM/yyyy').format(date);
    for (final e in plan.rows) {
      if (e.count < 1) continue;
      if (!context.mounted) return;
      await showLabelPrintDialog(context,
        title: '${e.count} label${e.count == 1 ? '' : 's'} · ${e.line.name}',
        allowQtyEdit: false,
        defaultCopies: e.count,
        items: [LabelData(name: e.line.name, code: e.line.code, batch: e.line.batch, date: dateStr)],
      );
    }
  }

  static Future<void> _printCartons(BuildContext context, String orgId, String? branchId, DateTime date, _Plan plan) async {
    if (branchId == null) { _snack(context, 'Choose a branch at the top first. Carton labels belong to the branch that holds the stock.'); return; }
    final madeOn = DateFormat('yyyy-MM-dd').format(date);
    final byProduct = <String, List<Map<String, dynamic>>>{};
    final names = <String, String>{};
    try {
      for (final e in plan.rows) {
        if (e.count < 1) continue;
        // Group cartons of the same quantity into one call each (full cartons together, the part carton alone).
        final qtys = e.cartonQtys();
        final groups = <int, int>{};
        for (final q in qtys) { groups[q] = (groups[q] ?? 0) + 1; }
        for (final g in groups.entries) {
          final r = await Supabase.instance.client.rpc('create_carton_labels', params: {
            'p_org': orgId, 'p_branch': branchId, 'p_product': e.line.productId,
            'p_cartons': g.value, 'p_qty': g.key, 'p_made_on': madeOn,
          });
          final m = Map<String, dynamic>.from(r as Map);
          final cartons = ((m['cartons'] as List?) ?? const []).map((x) => Map<String, dynamic>.from(x as Map)).toList();
          final nm = '${m['product'] ?? e.line.name}';
          names[e.line.productId] = nm;
          byProduct.putIfAbsent(e.line.productId, () => []).addAll([
            for (final c in cartons) {...c, 'made_on': m['made_on'], 'warranty_until': m['warranty_until']}]);
        }
      }
    } catch (err) {
      _snack(context, friendlyError('Could not make the carton labels', err));
      return;
    }
    String dateLine(Map<String, dynamic> c) {
      final w = DateTime.tryParse('${c['warranty_until'] ?? ''}');
      if (w != null) return 'Wty ${DateFormat('MM/yyyy').format(w)}';
      final m = DateTime.tryParse('${c['made_on'] ?? ''}') ?? date;
      return DateFormat('dd/MM/yyyy').format(m);
    }
    for (final entry in byProduct.entries) {
      if (!context.mounted) return;
      final nm = names[entry.key] ?? '';
      await showLabelPrintDialog(context,
        title: '${entry.value.length} carton label${entry.value.length == 1 ? '' : 's'} · $nm',
        allowQtyEdit: false,
        defaultCopies: 1,
        items: [for (final c in entry.value)
          LabelData(name: nm, code: '${c['carton']}', codeText: '${c['carton']}', qty: '${c['qty']} pcs', date: dateLine(c))],
      );
    }
  }
}

class _Row {
  final GrnLabelLine line;
  late final TextEditingController packCtl = TextEditingController(text: line.packSize > 0 ? '${line.packSize}' : '');
  late final TextEditingController countCtl = TextEditingController();
  bool countEdited = false;
  _Row(this.line);
  int get pack => int.tryParse(packCtl.text.trim()) ?? 0;
  int get count => int.tryParse(countCtl.text.trim()) ?? 0;

  int defaultCartons(bool part) {
    final p = pack;
    if (p < 1) return 0;
    return part ? (line.received / p).ceil() : line.received ~/ p;
  }

  /// Pieces in each carton to create: all full, except a last part carton when the count covers more than was received.
  List<int> cartonQtys() {
    final n = count; final p = pack;
    if (n < 1 || p < 1) return const [];
    final out = List<int>.filled(n, p);
    if (n * p > line.received) {
      final last = line.received - (n - 1) * p;
      out[n - 1] = last > 0 ? last : p;
    }
    return out;
  }
}

class _Plan {
  final bool cartons;
  final List<_Row> rows;
  _Plan(this.cartons, this.rows);
}

class _GrnLabelsDialog extends StatefulWidget {
  final String voucherNo, supplier; final DateTime date; final List<GrnLabelLine> lines; final bool hasBranch;
  const _GrnLabelsDialog({required this.voucherNo, required this.supplier, required this.date, required this.lines, required this.hasBranch});
  @override
  State<_GrnLabelsDialog> createState() => _GrnLabelsDialogState();
}

class _GrnLabelsDialogState extends State<_GrnLabelsDialog> {
  bool _cartons = true;
  bool _part = true;
  late final List<_Row> _rows = [for (final l in widget.lines) _Row(l)];

  @override
  void initState() { super.initState(); _reset(); }

  void _reset() {
    for (final r in _rows) {
      if (_cartons) {
        r.countCtl.text = r.pack > 0 ? '${r.defaultCartons(_part)}' : '';
      } else {
        r.countCtl.text = '${r.line.received}';
      }
      r.countEdited = false;
    }
  }

  int get _total => _rows.fold(0, (s, r) => s + (_cartons && r.pack < 1 ? 0 : r.count));

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      title: Text('Print labels · ${widget.voucherNo}', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
      content: SizedBox(width: 640, child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('${widget.supplier} · ${DateFormat('d MMM y').format(widget.date)} · ${widget.lines.length} item${widget.lines.length == 1 ? '' : 's'} received',
            style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
        const SizedBox(height: 14),
        const Text('What do you want to label?', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
        const SizedBox(height: 8),
        Row(children: [
          Expanded(child: _choice('Master packs', 'One numbered label per carton. Counting later scans the carton instead of counting pieces.', _cartons, () => setState(() { _cartons = true; _reset(); }))),
          const SizedBox(width: 10),
          Expanded(child: _choice('Individual pieces', 'One product label (name, barcode, date) for every piece received.', !_cartons, () => setState(() { _cartons = false; _reset(); }))),
        ]),
        const SizedBox(height: 14),
        Container(
          decoration: BoxDecoration(border: Border.all(color: AppTheme.border), borderRadius: BorderRadius.circular(10)),
          child: Column(children: [
            Container(
              color: const Color(0xFFF8FAFC),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(children: [
                const Expanded(flex: 5, child: Text('Item', style: _h)),
                const Expanded(flex: 2, child: Text('Received', style: _h)),
                if (_cartons) const Expanded(flex: 2, child: Text('Per carton', style: _h)),
                const Expanded(flex: 2, child: Text('Labels', textAlign: TextAlign.right, style: _h)),
              ]),
            ),
            for (final r in _rows) _row(r),
          ]),
        ),
        if (_cartons) ...[
          const SizedBox(height: 8),
          InkWell(
            onTap: () => setState(() { _part = !_part; for (final r in _rows) { if (!r.countEdited) r.countCtl.text = r.pack > 0 ? '${r.defaultCartons(_part)}' : ''; } }),
            child: Row(children: [
              Checkbox(value: _part, onChanged: (v) => setState(() { _part = v ?? true; for (final r in _rows) { if (!r.countEdited) r.countCtl.text = r.pack > 0 ? '${r.defaultCartons(_part)}' : ''; } })),
              const Expanded(child: Text('Also label a part-filled carton (it gets its own label with the leftover pieces)', style: TextStyle(fontSize: 12.5))),
            ]),
          ),
          if (!widget.hasBranch)
            const Padding(padding: EdgeInsets.only(top: 4), child: Text('Choose a branch at the top of the screen first. Carton labels belong to the branch that holds the stock.',
                style: TextStyle(fontSize: 12, color: AppTheme.danger))),
        ],
        const SizedBox(height: 8),
        const Text('Uses the label layouts and printer set up in Label Printing. Next you choose the layout and print.',
            style: TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
      ]))),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        ElevatedButton(
          onPressed: _total < 1 || (_cartons && !widget.hasBranch) ? null : () => Navigator.pop(context, _Plan(_cartons, _rows.where((r) => r.count > 0 && (!_cartons || r.pack > 0)).toList())),
          child: Text(_cartons ? 'Create & print $_total label${_total == 1 ? '' : 's'}' : 'Print $_total label${_total == 1 ? '' : 's'}'),
        ),
      ],
    );
  }

  static const _h = TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.textSecondary);

  Widget _choice(String t, String d, bool on, VoidCallback tap) => InkWell(
    borderRadius: BorderRadius.circular(12), onTap: tap,
    child: Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: on ? const Color(0xFFEFF6FF) : null,
        border: Border.all(color: on ? AppTheme.primary : AppTheme.border, width: 2),
        borderRadius: BorderRadius.circular(12)),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(on ? Icons.radio_button_checked : Icons.radio_button_off, size: 18, color: on ? AppTheme.primary : AppTheme.textSecondary),
        const SizedBox(width: 8),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(t, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 14)),
          const SizedBox(height: 3),
          Text(d, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary, height: 1.35)),
        ])),
      ]),
    ),
  );

  Widget _numField(TextEditingController c, ValueChanged<String> on, {bool enabled = true}) => SizedBox(
    width: 70,
    child: TextField(
      controller: c, enabled: enabled, textAlign: TextAlign.right, keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 8)),
      onChanged: on,
    ),
  );

  Widget _row(_Row r) {
    final noPack = _cartons && r.pack < 1;
    String? sub;
    if (_cartons && r.pack > 0 && r.count > 0) {
      final q = r.cartonQtys();
      final part = q.isNotEmpty && q.last < r.pack ? q.last : 0;
      sub = part > 0 ? '${q.length - 1} full carton${q.length - 1 == 1 ? '' : 's'} + 1 part carton of $part pcs' : '${q.length} full carton${q.length == 1 ? '' : 's'}';
    } else if (noPack) {
      sub = 'No pack size on the product. Type pieces per carton to label it.';
    }
    return Container(
      decoration: const BoxDecoration(border: Border(top: BorderSide(color: AppTheme.border))),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
        Expanded(flex: 5, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(r.line.name, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700)),
          if (sub != null) Text(sub, style: TextStyle(fontSize: 11.5, color: noPack ? AppTheme.danger : AppTheme.textSecondary)),
        ])),
        Expanded(flex: 2, child: Text('${r.line.received}', style: const TextStyle(fontSize: 13.5))),
        if (_cartons) Expanded(flex: 2, child: Align(alignment: Alignment.centerLeft, child: _numField(r.packCtl, (_) => setState(() {
          if (!r.countEdited) r.countCtl.text = r.pack > 0 ? '${r.defaultCartons(_part)}' : '';
        })))),
        Expanded(flex: 2, child: Align(alignment: Alignment.centerRight, child: _numField(r.countCtl, (_) => setState(() => r.countEdited = true), enabled: !noPack))),
      ]),
    );
  }
}
