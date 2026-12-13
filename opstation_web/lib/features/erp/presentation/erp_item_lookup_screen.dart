import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/utils/friendly_error.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/scan_bar.dart';
import '../../../core/widgets/scan_feedback.dart';
import '../../auth/auth_controller.dart';

/// Item Lookup: a kiosk-style screen. Scan anything (barcode, SKU, pack barcode, carton label or serial)
/// and see the item: name, picture, stock, last purchase date and the oldest warranty still in stock.
/// The result stays until another item is scanned or it is closed with the X.
class ErpItemLookupScreen extends ConsumerStatefulWidget {
  const ErpItemLookupScreen({super.key});
  @override
  ConsumerState<ErpItemLookupScreen> createState() => _ErpItemLookupScreenState();
}

class _ErpItemLookupScreenState extends ConsumerState<ErpItemLookupScreen> {
  Map<String, dynamic>? _item;
  String? _missed; // the code that matched nothing
  bool _busy = false;
  final _qty = NumberFormat('#,##0.##');
  final _date = DateFormat('d MMM y');

  Future<ScanOutcome> _scan(String code, double _) async {
    final org = ref.read(currentUserProvider)?.orgId;
    if (org == null) return const ScanOutcome(false, 'Not signed in');
    setState(() => _busy = true);
    try {
      final r = await Supabase.instance.client.rpc('item_lookup', params: {'p_org': org, 'p_code': code});
      final m = r is Map ? Map<String, dynamic>.from(r) : <String, dynamic>{};
      if (!mounted) return const ScanOutcome(true, '');
      if (m['found'] == true) {
        setState(() { _item = m; _missed = null; _busy = false; });
        ScanFeedback.ok();
        return ScanOutcome(true, '${m['name']}');
      }
      setState(() { _item = null; _missed = code; _busy = false; });
      return ScanOutcome(false, 'No item found for $code');
    } catch (e) {
      if (mounted) setState(() => _busy = false);
      return ScanOutcome(false, friendlyError('Could not look that up', e));
    }
  }

  // ── Pieces ────────────────────────────────────────────────────────────────
  Widget _photo(String? url, double size) => Container(
        width: size, height: size,
        decoration: BoxDecoration(color: const Color(0xFFF1F5F9), borderRadius: BorderRadius.circular(16), border: Border.all(color: AppTheme.border)),
        clipBehavior: Clip.antiAlias,
        child: (url == null || url.isEmpty)
            ? Icon(Icons.image_outlined, size: size * 0.3, color: const Color(0xFF94A3B8))
            : Image.network(url, fit: BoxFit.contain,
                errorBuilder: (_, __, ___) => Icon(Icons.broken_image_outlined, size: size * 0.3, color: const Color(0xFF94A3B8))),
      );

  Widget _fact(IconData icon, String label, String value, {String? sub, Color? color, bool big = false}) => Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(14), border: Border.all(color: AppTheme.border)),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, size: 22, color: color ?? AppTheme.primary),
          const SizedBox(width: 12),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(label, style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
            const SizedBox(height: 2),
            Text(value, style: TextStyle(fontSize: big ? 34 : 22, fontWeight: FontWeight.w800, color: color ?? const Color(0xFF0F172A), height: 1.15)),
            if (sub != null) Padding(padding: const EdgeInsets.only(top: 3), child: Text(sub, style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary))),
          ])),
        ]),
      );

  /// No purchase on record: show the last transfer in from another branch.
  Widget _cameIn(Map<String, dynamic> li) {
    final d = DateTime.tryParse('${li['date'] ?? ''}')?.toLocal();
    final v = '${li['voucher'] ?? ''}';
    final parts = <String>[
      if (v.isNotEmpty) v,
      '+${_qty.format((li['qty'] as num?) ?? 0)}',
      if ('${li['from_branch'] ?? ''}'.isNotEmpty) 'from ${li['from_branch']}',
      if ('${li['branch'] ?? ''}'.isNotEmpty) 'to ${li['branch']}',
      if (d != null) _ago(d),
    ];
    return _fact(Icons.move_to_inbox_outlined, 'No purchase on record — last transfer in',
        d == null ? 'Stock transfer' : _date.format(d), sub: parts.join(' · '));
  }

  Widget _stockCard(double stock, double limit, Color color, bool out) {
    final low = limit > 0 && stock <= limit;
    final sub = [
      if (out) 'Out of stock',
      if (limit > 0) 'Low stock limit ${_qty.format(limit)}',
    ].join(' · ');
    return Stack(children: [
      _fact(Icons.inventory_2_outlined, 'Available stock', _qty.format(stock), big: true, color: color, sub: sub.isEmpty ? null : sub),
      if (low)
        Positioned(top: 12, right: 12, child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(color: AppTheme.danger, borderRadius: BorderRadius.circular(999)),
          child: const Text('Consider Reordering', style: TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.w800)),
        )),
    ]);
  }

  Widget _wentOut(Map<String, dynamic> lo) {
    final d = DateTime.tryParse('${lo['date'] ?? ''}')?.toLocal();
    final v = '${lo['voucher'] ?? ''}';
    final parts = <String>[
      if (v.isNotEmpty) v,
      '-${_qty.format((lo['qty'] as num?) ?? 0)}',
      if ('${lo['party'] ?? ''}'.isNotEmpty) '${lo['party']}',
      if ('${lo['to_branch'] ?? ''}'.isNotEmpty) '${lo['branch']} → ${lo['to_branch']}' else if ('${lo['branch'] ?? ''}'.isNotEmpty) 'from ${lo['branch']}',
      if (d != null) _ago(d),
    ];
    return _fact(Icons.outbox_outlined, 'Last movement out',
        '${lo['type'] ?? 'Out'}${d == null ? '' : ' · ${_date.format(d)}'}', sub: parts.join(' · '));
  }

  Widget _counted(Map<String, dynamic> lc) {
    final d = DateTime.tryParse('${lc['date'] ?? ''}')?.toLocal();
    final diff = (lc['diff'] as num?)?.toDouble();
    final parts = <String>[
      if ('${lc['count_no'] ?? ''}'.isNotEmpty) '${lc['count_no']}',
      'counted ${_qty.format((lc['qty'] as num?) ?? 0)}',
      if (diff != null && diff.abs() >= 0.01) 'difference ${diff > 0 ? '+' : ''}${_qty.format(diff)}',
      if (d != null) _ago(d),
    ];
    final by = '${lc['by'] ?? ''}';
    return _fact(Icons.fact_check_outlined, 'Last counted by',
        '${by.isEmpty ? 'Unknown' : by}${d == null ? '' : ' · ${_date.format(d)}'}', sub: parts.join(' · '));
  }

  String _ago(DateTime d) {
    final n = DateTime.now();
    final days = DateTime(n.year, n.month, n.day).difference(DateTime(d.year, d.month, d.day)).inDays;
    if (days <= 0) return 'today';
    if (days == 1) return 'yesterday';
    if (days < 60) return '$days days ago';
    final m = days ~/ 30;
    return m < 24 ? '$m months ago' : '${m ~/ 12} years ago';
  }

  Widget _result(Map<String, dynamic> m, bool narrow) {
    final stock = (m['stock_total'] as num?)?.toDouble() ?? 0;
    final branches = [for (final b in (m['branches'] as List? ?? const [])) Map<String, dynamic>.from(b as Map)];
    final last = DateTime.tryParse('${m['last_purchase_date'] ?? ''}');
    final oldest = DateTime.tryParse('${m['oldest_warranty'] ?? ''}');
    final hasWarranty = ((m['warranty_months'] as num?)?.toInt() ?? 0) > 0 || oldest != null;
    final limit = (m['low_stock_limit'] as num?)?.toDouble() ?? 0;
    final mov = '${m['movement_category'] ?? ''}';
    final stockColor = stock <= 0 ? AppTheme.danger : const Color(0xFF0F172A);

    Widget warranty() {
      if (oldest == null) return _fact(Icons.verified_outlined, 'Oldest warranty in stock', 'Not recorded', sub: 'No batch or carton in stock carries a warranty date.', color: AppTheme.textSecondary);
      final n = DateTime.now();
      final days = DateTime(oldest.year, oldest.month, oldest.day).difference(DateTime(n.year, n.month, n.day)).inDays;
      final left = days < 0 ? 'Expired ${-days} days ago' : (days < 31 ? '$days days left' : (days ~/ 30 >= 12 ? '${days ~/ 365} y ${(days % 365) ~/ 30} m left' : '${days ~/ 30} months left'));
      final color = days < 0 ? AppTheme.danger : (days <= 90 ? AppTheme.warning : AppTheme.success);
      return _fact(Icons.verified_outlined, 'Oldest warranty in stock', _date.format(oldest), sub: left, color: color);
    }

    final facts = <Widget>[
      _stockCard(stock, limit, stockColor, branches.isEmpty && stock <= 0),
      if (branches.isNotEmpty)
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(14), border: Border.all(color: AppTheme.border)),
          child: Wrap(spacing: 8, runSpacing: 8, children: [
            for (final b in branches)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(color: const Color(0xFFF1F5F9), borderRadius: BorderRadius.circular(10)),
                child: Text('${b['branch']}: ${_qty.format((b['qty'] as num?) ?? 0)}', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              ),
          ]),
        ),
      if (last != null || m['last_in'] == null)
        _fact(Icons.shopping_cart_checkout_outlined, 'Last purchase',
            last == null ? 'No purchase on record' : _date.format(last),
            sub: last == null ? null : '${_ago(last)}${'${m['last_purchase_no'] ?? ''}'.isEmpty ? '' : ' · ${m['last_purchase_no']}'}')
      else
        _cameIn(Map<String, dynamic>.from(m['last_in'] as Map)),
      if (m['last_out'] != null) _wentOut(Map<String, dynamic>.from(m['last_out'] as Map))
      else _fact(Icons.outbox_outlined, 'Last movement out', 'None on record', sub: 'No sale, branch transfer or purchase return yet.', color: AppTheme.textSecondary),
      if (m['last_count'] != null) _counted(Map<String, dynamic>.from(m['last_count'] as Map))
      else _fact(Icons.fact_check_outlined, 'Last counted by', 'Never counted', color: AppTheme.textSecondary),
      if (hasWarranty) warranty(),
    ];

    final head = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('${m['name'] ?? ''}', style: TextStyle(fontSize: narrow ? 22 : 30, fontWeight: FontWeight.w800, height: 1.2, color: const Color(0xFF0F172A))),
      const SizedBox(height: 8),
      Wrap(spacing: 8, runSpacing: 6, children: [
        _chip('SKU ${m['sku'] ?? '-'}'),
        if ('${m['barcode'] ?? ''}'.isNotEmpty) _chip('Barcode ${m['barcode']}'),
        if (mov.isNotEmpty) _chip(mov, accent: true),
        if (m['matched_as'] != null && m['matched_as'] != 'sku' && m['matched_as'] != 'barcode') _chip('Scanned: ${m['matched_as']}', accent: true),
      ]),
    ]);

    if (narrow) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Center(child: _photo(m['image_url'] as String?, 200)),
        const SizedBox(height: 14),
        head,
        const SizedBox(height: 14),
        for (final f in facts) Padding(padding: const EdgeInsets.only(bottom: 10), child: f),
      ]);
    }
    return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _photo(m['image_url'] as String?, 320),
      const SizedBox(width: 28),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        head,
        const SizedBox(height: 18),
        for (final f in facts) Padding(padding: const EdgeInsets.only(bottom: 12), child: f),
      ])),
    ]);
  }

  Widget _chip(String t, {bool accent = false}) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
            color: accent ? const Color(0xFFE0E7FF) : const Color(0xFFF1F5F9), borderRadius: BorderRadius.circular(999)),
        child: Text(t, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: accent ? const Color(0xFF3730A3) : AppTheme.textSecondary)),
      );

  Widget _empty(bool narrow) => Padding(
        padding: EdgeInsets.symmetric(vertical: narrow ? 40 : 80),
        child: Column(children: [
          Icon(_missed == null ? Icons.qr_code_scanner : Icons.search_off, size: narrow ? 72 : 110,
              color: _missed == null ? const Color(0xFFCBD5E1) : AppTheme.danger),
          const SizedBox(height: 16),
          Text(_missed == null ? 'Scan an item' : 'No item found',
              style: TextStyle(fontSize: narrow ? 22 : 30, fontWeight: FontWeight.w800, color: _missed == null ? const Color(0xFF64748B) : AppTheme.danger)),
          const SizedBox(height: 6),
          Text(_missed == null ? 'Barcode, SKU, pack barcode, carton label or serial' : 'Nothing matches "$_missed". Check the label and scan again.',
              textAlign: TextAlign.center, style: const TextStyle(fontSize: 14, color: AppTheme.textSecondary)),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, c) {
      final narrow = c.maxWidth < 760;
      return Container(
        color: AppTheme.background,
        child: SingleChildScrollView(
          padding: EdgeInsets.all(narrow ? 14 : 28),
          child: Center(child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1000),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text('Item Lookup', style: TextStyle(fontSize: narrow ? 22 : 28, fontWeight: FontWeight.w800)),
              const SizedBox(height: 4),
              const Text('Scan any item to see its stock, last purchase and oldest warranty.',
                  style: TextStyle(fontSize: 13.5, color: AppTheme.textSecondary)),
              const SizedBox(height: 14),
              ScanBar(onScan: _scan, showQty: false, camera: true, closeCameraOnScan: true, strongFeedback: false, hint: 'Scan or type a code, then Enter'),
              if (_busy) const Padding(padding: EdgeInsets.only(top: 10), child: LinearProgressIndicator(minHeight: 3)),
              const SizedBox(height: 18),
              if (_item != null)
                Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Align(alignment: Alignment.centerRight, child: TextButton.icon(
                    onPressed: () => setState(() { _item = null; _missed = null; }),
                    icon: const Icon(Icons.close, size: 18), label: const Text('Close'))),
                  _result(_item!, narrow),
                ])
              else _empty(narrow),
            ]),
          )),
        ),
      );
    });
  }
}
