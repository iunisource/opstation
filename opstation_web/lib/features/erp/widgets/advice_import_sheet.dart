import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/format/money.dart';
import '../../../core/layout/narrow_layout.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';

/// One advice line chosen for import.
class AdviceImportLine {
  final String adviceId, adviceNo, adviceLineId, partyId, partyType, partyName, details;
  final double amount;
  const AdviceImportLine({
    required this.adviceId, required this.adviceNo, required this.adviceLineId, required this.partyId,
    required this.partyType, required this.partyName, required this.details, required this.amount,
  });
}

/// Pick an approved payment advice, tick the lines to import. Lines already on a voucher show as
/// "Already posted / in draft" and cannot be ticked. [inThisVoucher] = advice line ids already on the open screen.
Future<List<AdviceImportLine>?> showAdviceImport(BuildContext context, {required String orgId, required Set<String> inThisVoucher}) {
  return showDialog<List<AdviceImportLine>>(
    context: context,
    builder: (_) => _AdviceImportDialog(orgId: orgId, inThisVoucher: inThisVoucher),
  );
}

class _AdviceImportDialog extends StatefulWidget {
  final String orgId;
  final Set<String> inThisVoucher;
  const _AdviceImportDialog({required this.orgId, required this.inThisVoucher});
  @override State<_AdviceImportDialog> createState() => _AdviceImportDialogState();
}

class _AdviceImportDialogState extends State<_AdviceImportDialog> {
  SupabaseClient get _db => Supabase.instance.client;
  bool _loading = true, _loadingLines = false;
  String? _err;
  List<Map<String, dynamic>> _advices = [];
  Map<String, int> _lineCount = {}, _usedCount = {};
  String _q = '';
  Map<String, dynamic>? _open;
  List<Map<String, dynamic>> _lines = [];
  Map<String, String> _usedBy = {}; // advice_line_id -> text such as "Posted in CPV-2026-0012"
  final Set<String> _sel = {};

  @override void initState() { super.initState(); _loadAdvices(); }

  Future<void> _loadAdvices() async {
    try {
      final a = await _db.from('payment_advices').select('id, advice_number, advice_date, status, grand_total, note, paid_at')
          .eq('org_id', widget.orgId).eq('status', 'approved').order('advice_date', ascending: false).order('created_at', ascending: false).limit(200);
      final ads = List<Map<String, dynamic>>.from(a as List);
      final ids = [for (final x in ads) x['id'] as String];
      final lc = <String, int>{}, uc = <String, int>{};
      if (ids.isNotEmpty) {
        final l = await _db.from('payment_advice_lines').select('advice_id').inFilter('advice_id', ids);
        for (final r in (l as List)) { lc['${r['advice_id']}'] = (lc['${r['advice_id']}'] ?? 0) + 1; }
        final u = await _db.from('cpv_voucher_lines').select('advice_id').inFilter('advice_id', ids);
        for (final r in (u as List)) { uc['${r['advice_id']}'] = (uc['${r['advice_id']}'] ?? 0) + 1; }
      }
      if (mounted) setState(() { _advices = ads; _lineCount = lc; _usedCount = uc; _loading = false; });
    } catch (e) {
      if (mounted) setState(() { _err = friendlyError('Could not load payment advices', e); _loading = false; });
    }
  }

  Future<void> _openAdvice(Map<String, dynamic> a) async {
    setState(() { _open = a; _loadingLines = true; _lines = []; _sel.clear(); _err = null; });
    try {
      final l = await _db.from('payment_advice_lines').select().eq('advice_id', a['id']).order('line_order');
      final lines = List<Map<String, dynamic>>.from(l as List);
      final used = <String, String>{};
      if (lines.isNotEmpty) {
        final u = await _db.from('cpv_voucher_lines').select('advice_line_id, voucher_id').inFilter('advice_line_id', [for (final x in lines) x['id']]);
        final vids = {for (final r in (u as List)) '${r['voucher_id']}'}.toList();
        final vmap = <String, Map<String, dynamic>>{};
        if (vids.isNotEmpty) {
          final v = await _db.from('cpv_vouchers').select('id, voucher_number, status').inFilter('id', vids);
          for (final r in (v as List)) { vmap['${r['id']}'] = Map<String, dynamic>.from(r as Map); }
        }
        for (final r in u) {
          final v = vmap['${r['voucher_id']}'];
          final no = '${v?['voucher_number'] ?? ''}';
          used['${r['advice_line_id']}'] = v?['status'] == 'posted' ? 'Already posted in $no' : 'Already added to draft $no';
        }
      }
      for (final id in widget.inThisVoucher) { used.putIfAbsent(id, () => 'Already in this voucher'); }
      if (mounted) setState(() { _lines = lines; _usedBy = used; _loadingLines = false; });
    } catch (e) {
      if (mounted) setState(() { _err = friendlyError('Could not load the advice lines', e); _loadingLines = false; });
    }
  }

  bool _free(Map<String, dynamic> l) => !_usedBy.containsKey('${l['id']}');
  double get _selTotal => _lines.where((l) => _sel.contains('${l['id']}')).fold(0.0, (s, l) => s + ((l['amount_to_pay'] as num?)?.toDouble() ?? 0));

  void _import() {
    final a = _open!;
    final out = [
      for (final l in _lines) if (_sel.contains('${l['id']}'))
        AdviceImportLine(
          adviceId: '${a['id']}', adviceNo: '${a['advice_number'] ?? ''}', adviceLineId: '${l['id']}',
          partyId: '${l['party_id'] ?? ''}', partyType: '${l['party_type'] ?? ''}', partyName: '${l['party_name'] ?? ''}',
          details: '${l['details'] ?? ''}', amount: (l['amount_to_pay'] as num?)?.toDouble() ?? 0,
        )
    ];
    Navigator.of(context).pop(out);
  }

  Widget _tag(String t, Color bg, Color fg) => Container(
        margin: const EdgeInsets.only(left: 6),
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(9)),
        child: Text(t, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: fg)),
      );

  @override
  Widget build(BuildContext context) {
    final narrow = isNarrowWidth(context);
    final inLines = _open != null;
    final shownAdvices = _advices.where((a) {
      final q = _q.trim().toLowerCase();
      return q.isEmpty || '${a['advice_number']} ${a['note'] ?? ''}'.toLowerCase().contains(q);
    }).toList();
    final free = _lines.where(_free).toList();
    final allOn = free.isNotEmpty && free.every((l) => _sel.contains('${l['id']}'));
    final fmt = DateFormat('dd MMM yyyy');
    return AlertDialog(
      insetPadding: narrow ? const EdgeInsets.symmetric(horizontal: 8, vertical: 12) : const EdgeInsets.symmetric(horizontal: 40, vertical: 24),
      contentPadding: EdgeInsets.fromLTRB(narrow ? 12 : 20, 8, narrow ? 12 : 20, 0),
      title: Row(children: [
        if (inLines) IconButton(icon: const Icon(Icons.arrow_back), visualDensity: VisualDensity.compact, onPressed: () => setState(() { _open = null; _sel.clear(); _err = null; _loadAdvices(); })),
        Expanded(child: Text(inLines ? 'Advice ${_open!['advice_number'] ?? ''}' : 'Import from payment advice', style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800))),
      ]),
      content: SizedBox(
        width: narrow ? double.maxFinite : 640,
        height: 440,
        child: _err != null
            ? Center(child: Text(_err!, style: const TextStyle(color: Colors.red)))
            : !inLines
                ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Text('Approved advices only. Pick one, then choose the lines to bring in.', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                    const SizedBox(height: 8),
                    TextField(decoration: const InputDecoration(isDense: true, hintText: 'Search advice number or note', prefixIcon: Icon(Icons.search, size: 18)), onChanged: (v) => setState(() => _q = v)),
                    const SizedBox(height: 8),
                    Expanded(child: _loading
                        ? const Center(child: CircularProgressIndicator())
                        : shownAdvices.isEmpty
                            ? const Center(child: Text('No approved payment advices.', style: TextStyle(color: AppTheme.textSecondary)))
                            : ListView.separated(
                                itemCount: shownAdvices.length,
                                separatorBuilder: (_, __) => const Divider(height: 1),
                                itemBuilder: (_, i) {
                                  final a = shownAdvices[i];
                                  final n = _lineCount['${a['id']}'] ?? 0, u = _usedCount['${a['id']}'] ?? 0;
                                  final d = DateTime.tryParse('${a['advice_date'] ?? ''}');
                                  return ListTile(
                                    dense: true, onTap: () => _openAdvice(a),
                                    title: Row(children: [
                                      Text('${a['advice_number'] ?? ''}', style: const TextStyle(fontWeight: FontWeight.w800, color: AppTheme.primary)),
                                      if (n > 0 && u >= n) _tag('Fully imported', const Color(0xFFE2E8F0), const Color(0xFF475569))
                                      else if (u > 0) _tag('$u of $n imported', const Color(0xFFFEF3C7), const Color(0xFFB45309)),
                                    ]),
                                    subtitle: Text('${d == null ? '' : fmt.format(d)} · $n line${n == 1 ? '' : 's'}${('${a['note'] ?? ''}').isEmpty ? '' : ' · ${a['note']}'}', maxLines: 1, overflow: TextOverflow.ellipsis),
                                    trailing: Text('Rs. ${money((a['grand_total'] as num?) ?? 0)}', style: const TextStyle(fontWeight: FontWeight.w700)),
                                  );
                                },
                              )),
                  ])
                : _loadingLines
                    ? const Center(child: CircularProgressIndicator())
                    : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Row(children: [
                          Checkbox(value: allOn, onChanged: free.isEmpty ? null : (v) => setState(() { if (v == true) { _sel.addAll(free.map((l) => '${l['id']}')); } else { _sel.clear(); } })),
                          Text(free.isEmpty ? 'All lines of this advice are already imported' : 'Select all available (${free.length})', style: const TextStyle(fontSize: 12.5)),
                        ]),
                        const Divider(height: 1),
                        Expanded(child: ListView.separated(
                          itemCount: _lines.length,
                          separatorBuilder: (_, __) => const Divider(height: 1),
                          itemBuilder: (_, i) {
                            final l = _lines[i]; final id = '${l['id']}'; final ok = _free(l); final on = _sel.contains(id);
                            final type = '${l['party_type'] ?? ''}';
                            return InkWell(
                              onTap: !ok ? null : () => setState(() { if (on) { _sel.remove(id); } else { _sel.add(id); } }),
                              child: Container(
                                color: !ok ? const Color(0xFFF8FAFC) : (on ? const Color(0xFFEFF6FF) : null),
                                padding: const EdgeInsets.symmetric(vertical: 6),
                                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                  Checkbox(value: !ok ? true : on, onChanged: !ok ? null : (v) => setState(() { if (v == true) { _sel.add(id); } else { _sel.remove(id); } })),
                                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                    Text('${l['party_name'] ?? ''}', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: ok ? null : AppTheme.textSecondary)),
                                    Wrap(spacing: 6, children: [
                                      Text(type == 'customer' ? 'Customer' : type == 'supplier' ? 'Supplier' : 'Other', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                                      if (('${l['details'] ?? ''}').isNotEmpty) Text('${l['details']}', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                                      if (('${l['bank_details'] ?? ''}').isNotEmpty) Text('${l['bank_details']}', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                                    ]),
                                    if (!ok) Padding(padding: const EdgeInsets.only(top: 3), child: Text(_usedBy[id]!, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Color(0xFF15803D)))),
                                  ])),
                                  Padding(padding: const EdgeInsets.only(right: 8, top: 10), child: Text(money((l['amount_to_pay'] as num?) ?? 0), style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: ok ? AppTheme.primary : AppTheme.textSecondary))),
                                ]),
                              ),
                            );
                          },
                        )),
                      ]),
      ),
      actions: [
        if (inLines) Padding(padding: const EdgeInsets.only(right: 8), child: Text('${_sel.length} selected · Rs. ${money(_selTotal)}', style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700))),
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        if (inLines) ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary), onPressed: _sel.isEmpty ? null : _import, child: Text('Import ${_sel.length} line${_sel.length == 1 ? '' : 's'}')),
      ],
    );
  }
}
