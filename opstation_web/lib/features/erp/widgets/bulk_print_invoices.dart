import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/format/time_format.dart';
import '../../../core/theme/app_theme.dart';
import '../services/voucher_meta.dart';
import '../services/voucher_pdf.dart';

/// Bulk print of Sales Invoices: pick a number range and how many copies of each, get ONE print preview
/// holding every invoice (copies of an invoice together). Works within the user's own access (row-level rules).
Future<void> showBulkPrintInvoices(
  BuildContext context, {
  required String orgId,
  required String orgName,
  String? branchId,
  String? defaultFrom,
  String? defaultTo,
}) {
  return showDialog(
    context: context,
    builder: (_) => _BulkPrintDialog(orgId: orgId, orgName: orgName, branchId: branchId, from: defaultFrom, to: defaultTo),
  );
}

class _BulkPrintDialog extends StatefulWidget {
  final String orgId, orgName;
  final String? branchId, from, to;
  const _BulkPrintDialog({required this.orgId, required this.orgName, this.branchId, this.from, this.to});
  @override
  State<_BulkPrintDialog> createState() => _BulkPrintDialogState();
}

class _BulkPrintDialogState extends State<_BulkPrintDialog> {
  static const _cap = 200; // invoices per run
  late final _from = TextEditingController(text: widget.from ?? '');
  late final _to = TextEditingController(text: widget.to ?? '');
  final _copies = TextEditingController(text: '1');
  bool _skipVoided = true;
  bool _busy = false;
  String? _err;
  String? _info;
  List<Map<String, dynamic>> _found = []; // id, voucher_number

  SupabaseClient get _c => Supabase.instance.client;

  /// "581", "0581" or "SI-2026-0581" → the real voucher number.
  Future<String?> _resolve(String raw) async {
    final t = raw.trim();
    if (t.isEmpty) return null;
    var q = _c.from('sales_invoices').select('voucher_number').eq('org_id', widget.orgId);
    if (widget.branchId != null) q = q.eq('branch_id', widget.branchId!);
    final exact = await q.eq('voucher_number', t).limit(1);
    if ((exact as List).isNotEmpty) return exact.first['voucher_number'] as String;
    final digits = t.replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.isEmpty) return null;
    var q2 = _c.from('sales_invoices').select('voucher_number').eq('org_id', widget.orgId);
    if (widget.branchId != null) q2 = q2.eq('branch_id', widget.branchId!);
    final r = await q2.ilike('voucher_number', '%-${digits.padLeft(4, '0')}')
        .order('voucher_number', ascending: false).limit(1);
    return (r as List).isEmpty ? null : r.first['voucher_number'] as String;
  }

  Future<void> _find() async {
    setState(() { _busy = true; _err = null; _info = null; _found = []; });
    try {
      final a = await _resolve(_from.text);
      final b = await _resolve(_to.text.trim().isEmpty ? _from.text : _to.text);
      if (a == null || b == null) {
        setState(() => _err = 'Could not find ${a == null ? 'the first' : 'the last'} invoice number. Try the full number, e.g. SI-2026-0575.');
        return;
      }
      final lo = a.compareTo(b) <= 0 ? a : b, hi = a.compareTo(b) <= 0 ? b : a;
      var q = _c.from('sales_invoices').select('id,voucher_number,is_voided').eq('org_id', widget.orgId)
          .gte('voucher_number', lo).lte('voucher_number', hi);
      if (widget.branchId != null) q = q.eq('branch_id', widget.branchId!);
      final rows = List<Map<String, dynamic>>.from(await q.order('voucher_number').limit(_cap + 1));
      final voided = rows.where((r) => r['is_voided'] == true).length;
      final use = _skipVoided ? rows.where((r) => r['is_voided'] != true).toList() : rows;
      setState(() {
        _found = use.take(_cap).toList();
        _info = '${use.length > _cap ? '$_cap+' : use.length} invoice(s) from $lo to $hi'
            '${_skipVoided && voided > 0 ? ' ($voided voided skipped)' : ''}'
            '${use.length > _cap ? ' — only the first $_cap will print; narrow the range for the rest' : ''}';
      });
    } catch (e) {
      setState(() => _err = 'Search failed: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _print() async {
    if (_found.isEmpty) return;
    final copies = (int.tryParse(_copies.text) ?? 1).clamp(1, 10);
    setState(() { _busy = true; _err = null; });
    try {
      final ids = _found.map((e) => e['id'] as String).toList();
      final invs = <String, Map<String, dynamic>>{};
      final items = <String, List<Map<String, dynamic>>>{};
      for (var i = 0; i < ids.length; i += 40) {
        final chunk = ids.sublist(i, i + 40 > ids.length ? ids.length : i + 40);
        final hs = await _c.from('sales_invoices')
            .select('*, customers(shop_name, code, address, contact_person, phone), sales_orders(voucher_number, remarks, customer_id, customers(shop_name, code, address, contact_person, phone)), delivery_orders(voucher_number), branches(name)')
            .inFilter('id', chunk);
        for (final h in hs as List) { invs[h['id'] as String] = Map<String, dynamic>.from(h); }
        final its = await _c.from('sales_invoice_items')
            .select('*, products(name, sku), uoms(abbreviation)').inFilter('invoice_id', chunk);
        for (final it in its as List) {
          (items[it['invoice_id'] as String] ??= []).add(Map<String, dynamic>.from(it));
        }
      }
      final metas = <String, VoucherMeta>{};
      final doc = VoucherPdf.newBatchDoc('Sales Invoices ${_found.first['voucher_number']} to ${_found.last['voucher_number']}');
      var n = 0;
      for (final f in _found) {
        final inv = invs[f['id']];
        if (inv == null) continue;
        final its = items[f['id']] ?? const <Map<String, dynamic>>[];
        final custId = (inv['customer_id'] as String?) ?? (inv['sales_orders']?['customer_id'] as String?);
        final mk = '$custId|${inv['created_by']}';
        final meta = metas[mk] ??= await VoucherMeta.fetch(orgId: widget.orgId, customerId: custId, createdById: inv['created_by'] as String?);

        final lines = its.where((it) => it['is_foc'] != true).map((it) {
          final qty = (it['qty_delivered'] as num?)?.toDouble() ?? 0;
          final price = (it['unit_price'] as num?)?.toDouble() ?? 0;
          final disc = ((it['discount'] as num?)?.toDouble() ?? 0).clamp(0.0, 100.0);
          return VoucherLine(
            product: it['products']?['name'] as String? ?? '-', sku: it['products']?['sku'] as String?,
            uom: it['uoms']?['abbreviation'] as String?, qty: qty, unitPrice: price,
            discountPct: disc, lineTotal: (qty * price) * (1 - disc / 100));
        }).toList();
        final foc = its.where((it) => it['is_foc'] == true).map((it) => VoucherLine(
          product: it['products']?['name'] as String? ?? '-', sku: it['products']?['sku'] as String?,
          uom: it['uoms']?['abbreviation'] as String?, qty: (it['qty_delivered'] as num?)?.toDouble() ?? 0)).toList();
        double sub = 0, dis = 0;
        for (final l in lines) {
          sub += l.qty * (l.unitPrice ?? 0);
          dis += l.qty * (l.unitPrice ?? 0) * ((l.discountPct ?? 0) / 100);
        }
        final date = inv['voucher_date'] != null ? DateFormat('d MMM yyyy').format(DateTime.parse(inv['voucher_date'] as String)) : null;
        final cust = (inv['customers'] as Map?) ?? (inv['sales_orders']?['customers'] as Map?);
        final createdAt = inv['created_at'] != null
            ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(inv['created_at'] as String).toLocal()) : null;
        final refs = <String, String>{};
        if (inv['sales_orders']?['voucher_number'] != null) refs['SO #'] = inv['sales_orders']['voucher_number'] as String;
        if (inv['delivery_orders']?['voucher_number'] != null) refs['DO #'] = inv['delivery_orders']['voucher_number'] as String;

        for (var k = 0; k < copies; k++) {
          await VoucherPdf.generateBytes(
            into: doc,
            watermark: VoucherPdf.voidMark(inv),
            voucherNumber: inv['voucher_number'] as String? ?? '-',
            voucherTypeLabel: 'Sales Invoice',
            checkedByLabel: 'Received By',
            orgName: widget.orgName,
            branchName: inv['branches']?['name'] as String?,
            date: date,
            customerOrSupplier: cust?['shop_name'] as String? ?? 'Walk-in',
            customerCode: cust?['code'] as String?,
            customerAddress: cust?['address'] as String?,
            customerContact: cust?['contact_person'] as String?,
            customerPhone: cust?['phone'] as String?,
            salespersonName: meta.salespersonName,
            remarks: inv['remarks'] as String?,
            lines: lines,
            focLines: foc.isEmpty ? null : foc,
            subtotal: sub, discountTotal: dis, grandTotal: sub - dis,
            preparedBy: meta.preparedBy, createdAt: createdAt, footerNote: meta.siFooter,
            relatedRefs: refs.isNotEmpty ? refs : null,
            approvedBy: inv['reviewed_by_name'] as String?,
            approvedAt: inv['reviewed_at'] != null
                ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(inv['reviewed_at'] as String).toLocal()) : null,
            approvedSignatureUrl: inv['reviewer_signature_url'] as String?,
            stampUrl: inv['review_stamp_url'] as String?,
          );
          n++;
        }
      }
      if (n == 0) { setState(() => _err = 'Nothing to print.'); return; }
      await VoucherPdf.showBatch(doc, 'Sales-Invoices-${_found.first['voucher_number']}-to-${_found.last['voucher_number']}');
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) setState(() => _err = 'Print failed: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() { _from.dispose(); _to.dispose(); _copies.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    final copies = (int.tryParse(_copies.text) ?? 1).clamp(1, 10);
    return AlertDialog(
      title: const Text('Bulk print invoices'),
      content: SizedBox(
        width: 440,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Enter the first and last invoice. You can type just the number (e.g. 575) or the full number.',
            style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
          const SizedBox(height: 12),
          Row(children: [
            Expanded(child: TextField(controller: _from, decoration: const InputDecoration(labelText: 'From invoice', hintText: 'SI-2026-0575', isDense: true),
              onChanged: (_) => setState(() { _found = []; _info = null; }))),
            const SizedBox(width: 10),
            Expanded(child: TextField(controller: _to, decoration: const InputDecoration(labelText: 'To invoice', hintText: 'SI-2026-0581', isDense: true),
              onChanged: (_) => setState(() { _found = []; _info = null; }))),
          ]),
          const SizedBox(height: 10),
          Row(children: [
            SizedBox(width: 150, child: TextField(controller: _copies, keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(2)],
              decoration: const InputDecoration(labelText: 'Prints of each (1–10)', isDense: true),
              onChanged: (_) => setState(() {}))),
            const SizedBox(width: 14),
            Expanded(child: CheckboxListTile(
              dense: true, contentPadding: EdgeInsets.zero, controlAffinity: ListTileControlAffinity.leading,
              title: const Text('Skip voided', style: TextStyle(fontSize: 13)),
              value: _skipVoided, onChanged: (v) => setState(() { _skipVoided = v ?? true; _found = []; _info = null; }))),
          ]),
          const SizedBox(height: 8),
          Align(alignment: Alignment.centerLeft, child: OutlinedButton.icon(
            onPressed: _busy || _from.text.trim().isEmpty ? null : _find,
            icon: const Icon(Icons.search, size: 16), label: const Text('Find invoices'))),
          if (_info != null) Padding(padding: const EdgeInsets.only(top: 10),
            child: Text('$_info${_found.isNotEmpty ? '\nWill print ${_found.length * copies} invoice copies (${_found.length} × $copies)' : ''}',
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600))),
          if (_err != null) Padding(padding: const EdgeInsets.only(top: 10),
            child: Text(_err!, style: const TextStyle(color: AppTheme.danger, fontSize: 12.5))),
          if (_busy) const Padding(padding: EdgeInsets.only(top: 12), child: LinearProgressIndicator()),
        ]),
      ),
      actions: [
        TextButton(onPressed: _busy ? null : () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton.icon(
          onPressed: _busy || _found.isEmpty ? null : _print,
          icon: const Icon(Icons.print_outlined, size: 18),
          label: Text(_found.isEmpty ? 'Print' : 'Print ${_found.length * copies}')),
      ],
    );
  }
}
