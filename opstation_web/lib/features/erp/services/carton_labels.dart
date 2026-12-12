import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/printing/label_printer.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';

/// Carton labels for stock that is already on the shelf (production cartons are made by
/// production itself). Each label is a real carton record: scanning it in a stock count
/// adds the whole carton, and the same carton cannot be counted twice in one round.
class CartonLabels {
  static void _snack(BuildContext c, String m) {
    if (!c.mounted) return;
    ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating));
  }

  /// Ask how many cartons (and pieces in each), make the numbers, then open the print window.
  static Future<void> createAndPrint(BuildContext context, {
    required String orgId,
    required String? branchId,
    required String productId,
    required String productName,
    required int packSize,
  }) async {
    if (branchId == null) { _snack(context, 'Choose a branch at the top first. Carton labels belong to the branch that holds the stock.'); return; }
    final cartonsCtl = TextEditingController(text: '1');
    final qtyCtl = TextEditingController(text: packSize > 0 ? '$packSize' : '');
    var madeOn = DateTime.now();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setD) => AlertDialog(
        title: Text('Carton labels · $productName'),
        content: SizedBox(width: 380, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Each label gets its own number. Stick it on the carton; counting then scans it instead of counting pieces.',
              style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
          const SizedBox(height: 14),
          Row(children: [
            Expanded(child: TextField(controller: cartonsCtl, autofocus: true, keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(labelText: 'How many cartons', isDense: true, border: OutlineInputBorder()))),
            const SizedBox(width: 12),
            Expanded(child: TextField(controller: qtyCtl, keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(labelText: 'Pieces in each carton', isDense: true, border: OutlineInputBorder()))),
          ]),
          const SizedBox(height: 8),
          const Text('Only label cartons that really hold that many pieces. A part-filled carton should get its own label with its own quantity.',
              style: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
          const SizedBox(height: 12),
          InkWell(
            onTap: () async {
              final d = await showDatePicker(context: ctx, initialDate: madeOn, firstDate: DateTime(2020), lastDate: DateTime.now());
              if (d != null) setD(() => madeOn = d);
            },
            child: InputDecorator(
              decoration: const InputDecoration(labelText: 'Made / received on', isDense: true, border: OutlineInputBorder(),
                  suffixIcon: Icon(Icons.calendar_today, size: 16),
                  helperText: 'Warranty (if the product has one) counts from this date.'),
              child: Text(DateFormat('dd/MM/yyyy').format(madeOn)),
            ),
          ),
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Create & print')),
        ],
      )),
    );
    if (ok != true) return;
    final n = int.tryParse(cartonsCtl.text.trim()) ?? 0;
    final q = int.tryParse(qtyCtl.text.trim()) ?? 0;
    if (n < 1 || n > 500) { _snack(context, 'Choose between 1 and 500 cartons.'); return; }
    if (q < 1) { _snack(context, 'Enter the pieces in each carton.'); return; }
    try {
      final r = await Supabase.instance.client.rpc('create_carton_labels', params: {
        'p_org': orgId, 'p_branch': branchId, 'p_product': productId, 'p_cartons': n, 'p_qty': q,
        'p_made_on': DateFormat('yyyy-MM-dd').format(madeOn),
      });
      final m = Map<String, dynamic>.from(r as Map);
      final cartons = ((m['cartons'] as List?) ?? const []).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      if (!context.mounted) return;
      await _print(context, '${m['product'] ?? productName}', [for (final c in cartons) {...c, 'made_on': m['made_on'], 'warranty_until': m['warranty_until']}]);
    } catch (e) {
      _snack(context, friendlyError('Could not make the carton labels', e));
    }
  }

  /// Reprint by carton number (type or paste one or more).
  static Future<void> reprint(BuildContext context, {required String orgId}) async {
    final ctl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Reprint carton labels'),
        content: SizedBox(width: 400, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Type or paste the carton numbers, separated by spaces, commas or new lines.',
              style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
          const SizedBox(height: 10),
          TextField(controller: ctl, autofocus: true, minLines: 2, maxLines: 5,
            decoration: const InputDecoration(hintText: 'C-2612-0004, C-2612-0005', border: OutlineInputBorder(), isDense: true)),
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Find & print')),
        ],
      ),
    );
    if (ok != true) return;
    final nos = ctl.text.split(RegExp(r'[\s,;]+')).map((e) => e.trim().toUpperCase()).where((e) => e.isNotEmpty).toSet().toList();
    if (nos.isEmpty) return;
    try {
      final r = await Supabase.instance.client.rpc('carton_label_info', params: {'p_org': orgId, 'p_nos': nos});
      final rows = (r as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      final found = rows.map((e) => '${e['carton']}').toSet();
      final missing = nos.where((n) => !found.contains(n)).toList();
      final usable = rows.where((e) => '${e['status']}' != 'void').toList();
      if (!context.mounted) return;
      if (missing.isNotEmpty) _snack(context, 'Not found: ${missing.join(', ')}');
      if (usable.isEmpty) return;
      final byProduct = <String, List<Map<String, dynamic>>>{};
      for (final e in usable) { byProduct.putIfAbsent('${e['product']}', () => []).add(e); }
      for (final entry in byProduct.entries) {
        if (!context.mounted) return;
        await _print(context, entry.key, entry.value);
      }
    } catch (e) {
      _snack(context, friendlyError('Could not look up the labels', e));
    }
  }

  static Future<void> _print(BuildContext context, String product, List<Map<String, dynamic>> cartons) {
    // Date line of the label: the warranty end (short, so it fits the small labels) when the product has a
    // warranty, otherwise the day the carton was made.
    String dateLine(Map<String, dynamic> c) {
      final w = DateTime.tryParse('${c['warranty_until'] ?? ''}');
      if (w != null) return 'Wty ${DateFormat('MM/yyyy').format(w)}';
      final m = DateTime.tryParse('${c['made_on'] ?? ''}') ?? DateTime.now();
      return DateFormat('dd/MM/yyyy').format(m);
    }
    return showLabelPrintDialog(context,
      title: '${cartons.length} carton label${cartons.length == 1 ? '' : 's'} · $product',
      allowQtyEdit: false,
      defaultCopies: 1,
      items: [for (final c in cartons)
        LabelData(name: product, code: '${c['carton']}', codeText: '${c['carton']}', qty: '${c['qty']} pcs', date: dateLine(c))],
    );
  }
}
