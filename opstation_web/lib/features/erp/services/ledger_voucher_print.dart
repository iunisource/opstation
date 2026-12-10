import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/format/time_format.dart';
import 'voucher_meta.dart';
import 'voucher_pdf.dart';

/// Print / PDF of an invoice opened from a ledger modal.
///
/// Customer ledger: Sales Invoice (SI) and Sales Return Invoice (SRI).
/// Supplier ledger: Purchase Invoice (PI) and Purchase Return Invoice (PRI).
///
/// It loads the same data the invoice's own screen loads and hands it to the same
/// [VoucherPdf] builder, so the PDF is the one you would get from that screen.
class LedgerVoucherPrint {
  /// The ledger entry types that have a printable invoice.
  static const types = {'Sales Invoice', 'Sale Return', 'Purchase Invoice', 'Purchase Return'};
  static bool supports(String type) => types.contains(type);

  /// [share] true = the share sheet / save; false = the print preview.
  static Future<void> run({
    required String type,
    required String id,
    required String orgId,
    required String orgName,
    bool share = false,
  }) async {
    switch (type) {
      case 'Sales Invoice':
        return _salesInvoice(id, orgId, orgName, share);
      case 'Sale Return':
        return _salesReturnInvoice(id, orgId, orgName, share);
      case 'Purchase Invoice':
        return _purchaseInvoice(id, orgId, orgName, share);
      case 'Purchase Return':
        return _purchaseReturnInvoice(id, orgId, orgName, share);
    }
    throw 'This entry has no invoice to print.';
  }

  static double _n(dynamic v) => (v as num?)?.toDouble() ?? 0;
  static String? _date(dynamic v) => v == null ? null : DateFormat('d MMM yyyy').format(DateTime.parse('$v'));
  static String? _stamp(dynamic v) =>
      v == null ? null : DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse('$v').toLocal());

  // ── Sales Invoice ────────────────────────────────────────────────────────
  static Future<void> _salesInvoice(String id, String orgId, String orgName, bool share) async {
    final c = Supabase.instance.client;
    final inv = await c
        .from('sales_invoices')
        .select('*, customers(shop_name, code, address, contact_person, phone), sales_orders(voucher_number, remarks, customer_id, customers(shop_name, code, address, contact_person, phone)), delivery_orders(voucher_number), branches(name)')
        .eq('id', id)
        .single();
    final items = List<Map<String, dynamic>>.from(await c.from('sales_invoice_items').select('*, products(name, sku), uoms(abbreviation)').eq('invoice_id', id));
    final custId = (inv['customer_id'] as String?) ?? (inv['sales_orders']?['customer_id'] as String?);
    final meta = await VoucherMeta.fetch(orgId: orgId, customerId: custId, createdById: inv['created_by'] as String?);

    final lines = <VoucherLine>[];
    final foc = <VoucherLine>[];
    for (final it in items) {
      final qty = _n(it['qty_delivered']);
      if (it['is_foc'] == true) {
        foc.add(VoucherLine(product: it['products']?['name'] as String? ?? '-', sku: it['products']?['sku'] as String?, uom: it['uoms']?['abbreviation'] as String?, qty: qty));
        continue;
      }
      final price = _n(it['unit_price']);
      final disc = _n(it['discount']).clamp(0.0, 100.0);
      lines.add(VoucherLine(
        product: it['products']?['name'] as String? ?? '-',
        sku: it['products']?['sku'] as String?,
        uom: it['uoms']?['abbreviation'] as String?,
        qty: qty,
        unitPrice: price,
        discountPct: disc,
        lineTotal: qty * price * (1 - disc / 100),
      ));
    }
    double subtotal = 0, discountTotal = 0;
    for (final l in lines) {
      subtotal += l.qty * (l.unitPrice ?? 0);
      discountTotal += l.qty * (l.unitPrice ?? 0) * ((l.discountPct ?? 0) / 100);
    }
    final cust = (inv['customers'] as Map?) ?? (inv['sales_orders']?['customers'] as Map?);
    final refs = <String, String>{};
    final so = inv['sales_orders']?['voucher_number'] as String?;
    final dc = inv['delivery_orders']?['voucher_number'] as String?;
    if (so != null) refs['SO #'] = so;
    if (dc != null) refs['DO #'] = dc;

    await VoucherPdf.printVoucher(
      share: share,
      watermark: VoucherPdf.voidMark(inv),
      voucherNumber: inv['voucher_number'] as String? ?? '-',
      voucherTypeLabel: 'Sales Invoice',
      checkedByLabel: 'Received By',
      orgName: orgName,
      branchName: inv['branches']?['name'] as String?,
      date: _date(inv['voucher_date']),
      customerOrSupplier: cust?['shop_name'] as String? ?? 'Walk-in',
      customerCode: cust?['code'] as String?,
      customerAddress: cust?['address'] as String?,
      customerContact: cust?['contact_person'] as String?,
      customerPhone: cust?['phone'] as String?,
      salespersonName: meta.salespersonName,
      remarks: inv['remarks'] as String?,
      lines: lines,
      focLines: foc.isEmpty ? null : foc,
      subtotal: subtotal,
      discountTotal: discountTotal,
      grandTotal: subtotal - discountTotal,
      preparedBy: meta.preparedBy,
      createdAt: _stamp(inv['created_at']),
      footerNote: meta.siFooter,
      relatedRefs: refs.isNotEmpty ? refs : null,
      approvedBy: inv['reviewed_by_name'] as String?,
      approvedAt: _stamp(inv['reviewed_at']),
      approvedSignatureUrl: inv['reviewer_signature_url'] as String?,
      stampUrl: inv['review_stamp_url'] as String?,
    );
  }

  // ── Sales Return Invoice ─────────────────────────────────────────────────
  static Future<void> _salesReturnInvoice(String id, String orgId, String orgName, bool share) async {
    final c = Supabase.instance.client;
    final inv = await c
        .from('sales_return_invoices')
        .select('*,customers(shop_name,code,address,contact_person,phone),branches(name),sales_returns(voucher_number)')
        .eq('id', id)
        .single();
    final items = List<Map<String, dynamic>>.from(await c.from('sales_return_invoice_items').select('*,products(name,sku),uoms(abbreviation)').eq('invoice_id', id));
    final meta = await VoucherMeta.fetch(orgId: orgId, customerId: inv['customer_id'] as String?, createdById: inv['created_by'] as String?);
    final cust = inv['customers'] as Map?;
    final srn = inv['sales_returns']?['voucher_number'] as String?;
    final remarks = ((inv['remarks'] as String?) ?? '').trim();

    await VoucherPdf.printVoucher(
      share: share,
      watermark: VoucherPdf.voidMark(inv),
      voucherNumber: inv['voucher_number'] as String? ?? '-',
      voucherTypeLabel: 'Sales Return Invoice',
      orgName: orgName,
      branchName: inv['branches']?['name'] as String?,
      date: _date(inv['voucher_date']),
      customerOrSupplier: cust?['shop_name'] as String? ?? 'Walk-in',
      customerAddress: cust?['address'] as String?,
      customerContact: cust?['contact_person'] as String?,
      customerPhone: cust?['phone'] as String?,
      salespersonName: meta.salespersonName,
      lines: [for (final it in items) _line(it, qtyKey: 'quantity', priceKey: 'unit_price')],
      subtotal: _n(inv['subtotal']),
      discountTotal: _n(inv['discount_total']),
      grandTotal: _n(inv['grand_total']),
      preparedBy: meta.preparedBy,
      footerNote: meta.footerNote,
      relatedRefs: srn != null ? {'SRN #': srn} : null,
      remarks: remarks.isEmpty ? null : remarks,
    );
  }

  // ── Purchase Invoice ─────────────────────────────────────────────────────
  static Future<void> _purchaseInvoice(String id, String orgId, String orgName, bool share) async {
    final c = Supabase.instance.client;
    final inv = await c
        .from('purchase_invoices')
        .select('*,suppliers(*),purchase_grns(voucher_number),purchase_orders(voucher_number),branches(name)')
        .eq('id', id)
        .single();
    final items = List<Map<String, dynamic>>.from(await c.from('purchase_invoice_items').select('*,products(name,sku),uoms(abbreviation)').eq('invoice_id', id));
    final meta = await VoucherMeta.fetch(orgId: orgId, customerId: null, createdById: inv['created_by'] as String?);
    final sup = inv['suppliers'] as Map?;
    final refs = <String, String>{};
    if (inv['purchase_grns']?['voucher_number'] != null) refs['GRN #'] = inv['purchase_grns']['voucher_number'] as String;
    if (inv['purchase_orders']?['voucher_number'] != null) refs['PO #'] = inv['purchase_orders']['voucher_number'] as String;
    final vNo = inv['vendor_invoice_no'] as String?;
    if (vNo != null && vNo.isNotEmpty) refs['Vendor Inv #'] = vNo;
    final vDesc = (inv['description'] as String?)?.trim();
    final posted = inv['is_locked'] as bool? ?? false;
    final footer = [
      if (vDesc != null && vDesc.isNotEmpty) vDesc,
      if ((meta.purchaseFooterNote ?? meta.footerNote) != null) (meta.purchaseFooterNote ?? meta.footerNote)!,
    ].join('\n\n').trim();

    await VoucherPdf.printVoucher(
      share: share,
      watermark: VoucherPdf.voidMark(inv),
      voucherNumber: inv['voucher_number'] as String? ?? '-',
      voucherTypeLabel: 'Purchase Invoice',
      orgName: orgName,
      branchName: inv['branches']?['name'] as String?,
      date: _date(inv['voucher_date']),
      customerOrSupplier: sup?['name'] as String?,
      customerAddress: sup?['address'] as String?,
      customerContact: sup?['contact_person'] as String?,
      customerPhone: (sup?['contact_number'] ?? sup?['phone']) as String?,
      lines: posted ? [for (final it in items) _line(it, qtyKey: 'qty_received', priceKey: 'unit_cost')] : [],
      subtotal: _n(inv['subtotal']),
      discountTotal: _n(inv['discount_total']),
      grandTotal: _n(inv['grand_total']),
      preparedBy: meta.preparedBy,
      createdAt: _stamp(inv['created_at']),
      approvedBy: inv['reviewed_by_name'] as String?,
      approvedAt: _stamp(inv['reviewed_at']),
      approvedSignatureUrl: inv['reviewer_signature_url'] as String?,
      stampUrl: inv['review_stamp_url'] as String?,
      footerNote: footer.isEmpty ? null : footer,
      relatedRefs: refs.isNotEmpty ? refs : null,
    );
  }

  // ── Purchase Return Invoice ──────────────────────────────────────────────
  static Future<void> _purchaseReturnInvoice(String id, String orgId, String orgName, bool share) async {
    final c = Supabase.instance.client;
    final inv = await c
        .from('purchase_return_invoices')
        .select('*, suppliers(*), branches(name), purchase_returns(voucher_number)')
        .eq('id', id)
        .single();
    final items = List<Map<String, dynamic>>.from(await c.from('purchase_return_invoice_items').select('*, products(name, sku, cost_price), uoms(abbreviation)').eq('voucher_id', id));
    final meta = await VoucherMeta.fetch(orgId: orgId, customerId: null, createdById: inv['created_by'] as String?);
    final sup = inv['suppliers'] as Map?;
    final prn = inv['purchase_returns']?['voucher_number'] as String?;

    await VoucherPdf.printVoucher(
      share: share,
      watermark: VoucherPdf.voidMark(inv),
      voucherNumber: inv['voucher_number'] as String? ?? '-',
      voucherTypeLabel: 'Purchase Return Invoice',
      orgName: orgName,
      branchName: inv['branches']?['name'] as String?,
      date: _date(inv['voucher_date']),
      customerOrSupplier: sup?['name'] as String? ?? 'Cash Supplier',
      customerAddress: sup?['address'] as String?,
      customerContact: sup?['contact_person'] as String?,
      customerPhone: (sup?['contact_number'] ?? sup?['phone']) as String?,
      lines: [for (final it in items) _line(it, qtyKey: 'quantity', priceKey: 'unit_price')],
      subtotal: _n(inv['subtotal']),
      discountTotal: _n(inv['discount_total']),
      grandTotal: _n(inv['grand_total']),
      preparedBy: meta.preparedBy,
      createdAt: _stamp(inv['created_at']),
      footerNote: meta.footerNote,
      relatedRefs: prn != null ? {'PRN #': prn} : null,
    );
  }

  static VoucherLine _line(Map<String, dynamic> it, {required String qtyKey, required String priceKey}) {
    final qty = _n(it[qtyKey]);
    final price = _n(it[priceKey]);
    final disc = _n(it['discount']);
    final lt = (it['line_total'] as num?)?.toDouble() ?? qty * price * (1 - disc / 100);
    return VoucherLine(
      product: it['products']?['name'] as String? ?? '-',
      sku: it['products']?['sku'] as String?,
      uom: it['uoms']?['abbreviation'] as String?,
      qty: qty,
      unitPrice: price,
      discountPct: disc,
      lineTotal: lt,
    );
  }
}
