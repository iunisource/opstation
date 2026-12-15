import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../core/theme/app_theme.dart';
import '../../core/utils/friendly_error.dart';
import '../reports/pdf/report_pdf_builder.dart';

/// "Check distances": recomputes every day of a claim the same way the web Trip Summary does (road km between the
/// visits INCLUDING the drive back) and shows it against what was claimed. An approver can apply the difference to a
/// pending claim. Returns true if anything was changed.
Future<bool> showCheckDistances(
  BuildContext context, {
  required Map<String, dynamic> claim,
  required List<Map<String, dynamic>> lines,
  required Set<String> skipTrips, // already approved on another claim, or adjusted by an approver
  required bool canFix,
  double? rate,
}) async {
  final r = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _CheckDialog(claim: claim, lines: lines, skip: skipTrips, canFix: canFix, rate: rate),
  );
  return r ?? false;
}

class _Row {
  final Map<String, dynamic> line;
  double? server;
  String? error;
  bool apply = false;
  bool skipped;
  _Row(this.line, this.skipped);
  double get claimed => ((line['km'] as num?) ?? 0).toDouble();
  double get diff => (server ?? claimed) - claimed;
}

class _CheckDialog extends StatefulWidget {
  final Map<String, dynamic> claim;
  final List<Map<String, dynamic>> lines;
  final Set<String> skip;
  final bool canFix;
  final double? rate;
  const _CheckDialog({required this.claim, required this.lines, required this.skip, required this.canFix, this.rate});
  @override
  State<_CheckDialog> createState() => _CheckDialogState();
}

class _CheckDialogState extends State<_CheckDialog> {
  late final List<_Row> _rows = [
    for (final l in widget.lines)
      if ((l['trip_id'] ?? '') != '') _Row(l, widget.skip.contains('${l['trip_id']}')),
  ];
  int _done = 0;
  bool _busy = true, _changed = false;
  String? _msg;
  SupabaseClient get _db => Supabase.instance.client;

  @override
  void initState() { super.initState(); _run(); }

  Future<void> _run() async {
    // a few trips at a time: each one asks for road distances
    final todo = _rows.where((r) => !r.skipped).toList();
    for (var i = 0; i < todo.length; i += 3) {
      await Future.wait(todo.sublist(i, i + 3 > todo.length ? todo.length : i + 3).map(_compute));
      if (mounted) setState(() => _done = (i + 3).clamp(0, todo.length));
    }
    if (mounted) setState(() { _busy = false; for (final r in _rows) { r.apply = widget.canFix && r.server != null && r.diff > 0.5; } });
  }

  Future<void> _compute(_Row r) async {
    final id = '${r.line['trip_id']}';
    try {
      final t = await _db.from('trips').select().eq('id', id).maybeSingle();
      if (t == null) { r.error = 'trip not found'; return; }
      final visits = List<Map<String, dynamic>>.from(
          await _db.from('visits').select().eq('trip_id', id).order('timestamp', ascending: true));
      final ids = {for (final v in visits) if (v['customer_id'] != null) v['customer_id'] as String}.toList();
      final custs = <String, Map<String, dynamic>>{};
      for (var i = 0; i < ids.length; i += 400) {
        final chunk = ids.sublist(i, i + 400 > ids.length ? ids.length : i + 400);
        for (final c in await _db.from('customers').select('id, shop_name, code').inFilter('id', chunk)) {
          custs[c['id'] as String] = Map<String, dynamic>.from(c);
        }
      }
      final ctx = await TripReportContext.buildRoad(trip: Map<String, dynamic>.from(t), visits: visits, customersById: custs);
      r.server = double.parse(ctx.totalDistanceKm.toStringAsFixed(2));
    } catch (e) {
      r.error = 'could not compute';
    }
  }

  Future<void> _apply() async {
    setState(() { _busy = true; _msg = null; });
    var n = 0;
    try {
      for (final r in _rows.where((r) => r.apply && r.server != null)) {
        await _db.rpc('reimb_fix_line_km', params: {
          'p_claim': widget.claim['id'], 'p_trip': r.line['trip_id'], 'p_km': r.server,
        });
        n++;
      }
      _changed = n > 0;
      if (mounted) Navigator.of(context).pop(_changed);
    } catch (e) {
      if (mounted) setState(() { _busy = false; _msg = friendlyError('Could not update', e); });
    }
  }

  String _d(dynamic day) => '$day'.substring(0, 10);
  String _k(double v) => '${v.toStringAsFixed(2)} km';

  @override
  Widget build(BuildContext context) {
    final pending = _rows.where((r) => r.apply).toList();
    final addKm = pending.fold<double>(0, (s, r) => s + r.diff);
    return AlertDialog(
      title: const Text('Check distances'),
      content: SizedBox(
        width: 620,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Each day is recomputed the way the web Trip Summary does it: road km between the visits plus the drive back to the end location.',
              style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
          const SizedBox(height: 8),
          if (_busy) Padding(padding: const EdgeInsets.symmetric(vertical: 6),
              child: LinearProgressIndicator(value: _rows.isEmpty ? null : _done / (_rows.where((r) => !r.skipped).length.clamp(1, 9999)))),
          Flexible(child: SingleChildScrollView(child: Table(
            columnWidths: const {0: FlexColumnWidth(1.3), 1: FlexColumnWidth(1), 2: FlexColumnWidth(1), 3: FlexColumnWidth(1), 4: FixedColumnWidth(52)},
            defaultVerticalAlignment: TableCellVerticalAlignment.middle,
            children: [
              TableRow(children: [for (final h in ['Day', 'Claimed', 'Trip Summary', 'Difference', '']) Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text(h, style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)))]),
              for (final r in _rows) TableRow(children: [
                Padding(padding: const EdgeInsets.symmetric(vertical: 5), child: Text(_d(r.line['day']), style: const TextStyle(fontSize: 12.5))),
                Text(_k(r.claimed), style: const TextStyle(fontSize: 12.5)),
                Text(r.skipped ? 'kept as is' : r.server != null ? _k(r.server!) : (r.error ?? '…'),
                    style: TextStyle(fontSize: 12.5, color: r.skipped || r.error != null ? AppTheme.textSecondary : null)),
                Text(r.server == null ? '' : r.diff.abs() < 0.05 ? 'matches' : '${r.diff > 0 ? '+' : ''}${r.diff.toStringAsFixed(2)} km',
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700,
                        color: r.server == null ? null : r.diff.abs() < 0.05 ? const Color(0xFF047857) : r.diff > 0 ? const Color(0xFFB45309) : const Color(0xFF1D4ED8))),
                widget.canFix && r.server != null && r.diff.abs() >= 0.05
                    ? Checkbox(value: r.apply, onChanged: _busy ? null : (v) => setState(() => r.apply = v ?? false))
                    : const SizedBox(),
              ]),
            ],
          ))),
          if (!_busy && pending.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 10),
            child: Text('Updating ${pending.length} day${pending.length == 1 ? '' : 's'}: ${addKm >= 0 ? '+' : ''}${addKm.toStringAsFixed(2)} km'
                '${widget.rate != null ? ' (about ${addKm >= 0 ? '+' : '-'}Rs ${(addKm.abs() * widget.rate!).round()})' : ''}',
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700))),
          if (!_busy && !widget.canFix) const Padding(padding: EdgeInsets.only(top: 10),
            child: Text('This claim cannot be changed from here (it is approved or paid, or you are not an approver). Shown for checking only.',
                style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
          if (_msg != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_msg!, style: const TextStyle(color: AppTheme.danger, fontSize: 12.5))),
        ]),
      ),
      actions: [
        TextButton(onPressed: _busy && _msg == null && _done < 1 ? null : () => Navigator.of(context).pop(_changed), child: const Text('Close')),
        if (widget.canFix)
          FilledButton(onPressed: _busy || pending.isEmpty ? null : _apply,
              child: Text(pending.isEmpty ? 'Apply' : 'Apply to ${pending.length}')),
      ],
    );
  }
}

/// Automatic correction used when an approver opens a PENDING claim: trips closed by the cut-off get their end
/// location after the phone may already have sent the claim, which left the drive back out. For those trips only,
/// a distance that is more than 0.5 km SHORT of the Trip Summary figure is raised to it (never lowered), and logged.
/// Everything else is left for "Check distances". Returns the number of days corrected and the km added.
Future<({int days, double km})> autoCorrectCutoffReturn({
  required Map<String, dynamic> claim,
  required List<Map<String, dynamic>> lines,
  required Set<String> skipTrips,
}) async {
  final db = Supabase.instance.client;
  var days = 0;
  var added = 0.0;
  try {
    final ids = [for (final l in lines) if ((l['trip_id'] ?? '') != '' && !skipTrips.contains('${l['trip_id']}')) '${l['trip_id']}'];
    if (ids.isEmpty) return (days: 0, km: 0.0);
    final cut = <String>{};
    for (var i = 0; i < ids.length; i += 40) {
      final chunk = ids.sublist(i, i + 40 > ids.length ? ids.length : i + 40);
      for (final t in await db.from('trips').select('id, close_reason, end_lat').inFilter('id', chunk)) {
        if (t['close_reason'] == 'cutoff' && t['end_lat'] != null) cut.add('${t['id']}');
      }
    }
    final todo = [for (final l in lines) if (cut.contains('${l['trip_id']}')) l];
    for (var i = 0; i < todo.length; i += 3) {
      await Future.wait(todo.sublist(i, i + 3 > todo.length ? todo.length : i + 3).map((l) async {
        try {
          final id = '${l['trip_id']}';
          final t = await db.from('trips').select().eq('id', id).maybeSingle();
          if (t == null) return;
          final visits = List<Map<String, dynamic>>.from(
              await db.from('visits').select().eq('trip_id', id).order('timestamp', ascending: true));
          final cids = {for (final v in visits) if (v['customer_id'] != null) v['customer_id'] as String}.toList();
          final custs = <String, Map<String, dynamic>>{};
          for (var j = 0; j < cids.length; j += 400) {
            final chunk = cids.sublist(j, j + 400 > cids.length ? cids.length : j + 400);
            for (final c in await db.from('customers').select('id, shop_name, code').inFilter('id', chunk)) {
              custs[c['id'] as String] = Map<String, dynamic>.from(c);
            }
          }
          final ctx = await TripReportContext.buildRoad(trip: Map<String, dynamic>.from(t), visits: visits, customersById: custs);
          final server = double.parse(ctx.totalDistanceKm.toStringAsFixed(2));
          final claimed = ((l['km'] as num?) ?? 0).toDouble();
          if (server - claimed > 0.5) {
            await db.rpc('reimb_fix_line_km', params: {
              'p_claim': claim['id'], 'p_trip': id, 'p_km': server,
              'p_note': 'Automatic: drive back added (trip closed by the cut-off)',
            });
            days++;
            added += server - claimed;
          }
        } catch (_) {/* leave it for Check distances */}
      }));
    }
  } catch (_) {}
  return (days: days, km: added);
}
