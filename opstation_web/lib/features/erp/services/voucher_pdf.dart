// ignore_for_file: avoid_web_libraries_in_flutter
import 'dart:html' as html;
import 'dart:typed_data';
import 'package:intl/intl.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import '../../../core/pdf/pdf_output.dart';
import '../../../core/pdf/rtl_text_image.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/format/time_format.dart';

/// Shared PDF generator for ERP vouchers (SO, DO, SI, PO, GRN, PI, etc.)
class VoucherPdf {
  /// 'VOIDED' when a document map is voided/cancelled, else null. Handles the
  /// different void markers used across voucher tables.
  /// Page watermark for a voucher: VOIDED / CANCELLED, or DRAFT while it is still a draft.
  static String? docMark(Map? d) {
    final m = voidMark(d);
    if (m != null) return m;
    final st = (d?['status'] ?? '').toString().toLowerCase();
    return st == 'draft' ? 'DRAFT' : null;
  }

  static String? voidMark(Map? d) {
    if (d == null) return null;
    final st = (d['status'] ?? '').toString().toLowerCase();
    final voided = d['is_voided'] == true ||
        (d['voided_at'] != null && d['voided_at'].toString().isNotEmpty) ||
        st == 'void' || st == 'voided';
    if (voided) return 'VOIDED';
    if (st == 'cancelled' || st == 'canceled') return 'CANCELLED';
    return null;
  }

  /// Tiled grid of small diagonal stamps drawn OVER each page (foreground, low
  /// opacity). Many small stamps instead of one big one, so several are always
  /// readable no matter which boxes/text they cross, and filled boxes can't
  /// hide it (a background watermark was covered by the shaded panels).
  static pw.Widget _watermarkLayer(String text) {
    pw.Widget stamp() => pw.Transform.rotate(
          angle: 0.45,
          child: pw.Container(
            padding: const pw.EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: pw.BoxDecoration(
              border: pw.Border.all(color: PdfColors.red, width: 2.2),
              borderRadius: pw.BorderRadius.circular(6),
            ),
            child: pw.Column(mainAxisSize: pw.MainAxisSize.min, children: [
              pw.Text(text,
                  style: pw.TextStyle(
                      fontSize: 24,
                      fontWeight: pw.FontWeight.bold,
                      color: PdfColors.red,
                      letterSpacing: 2)),
              pw.Text('NOT VALID',
                  style: pw.TextStyle(
                      fontSize: 7,
                      fontWeight: pw.FontWeight.bold,
                      color: PdfColors.red,
                      letterSpacing: 2)),
            ]),
          ),
        );
    const rows = 7;
    const cols = 3;
    return pw.FullPage(
      ignoreMargins: true,
      child: pw.Opacity(
        opacity: 0.22,
        child: pw.Column(
          mainAxisAlignment: pw.MainAxisAlignment.spaceEvenly,
          children: [
            for (var r = 0; r < rows; r++)
              pw.Padding(
                // Stagger alternate rows so stamps form a brick pattern.
                padding: pw.EdgeInsets.only(
                    left: r.isOdd ? 90 : 0, right: r.isOdd ? 0 : 90),
                child: pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceEvenly,
                  children: [for (var c = 0; c < cols; c++) stamp()],
                ),
              ),
          ],
        ),
      ),
    );
  }

  static const _accent = PdfColor.fromInt(0xFF2563EB);
  static const _muted = PdfColor.fromInt(0xFF64748B);
  static const _border = PdfColor.fromInt(0xFF334155); // dark slate: outlines stay clear on photocopies and b/w printers
  static const _bg = PdfColor.fromInt(0xFFF8FAFC);
  static const _label = PdfColor.fromInt(0xFF1E293B); // row names: dark and bold so they survive printing

  static bool _isPurchaseType(String voucherTypeLabel) =>
      voucherTypeLabel.toLowerCase().contains('purchase') ||
      voucherTypeLabel.toLowerCase().contains('grn');

  /// Reads the org-level "show company name" flag from app_config for the
  /// relevant document family. RLS scopes app_config to the current org, so no
  /// org id is needed. Defaults to SHOWING the name when the flag is unset, so
  /// existing prints are unchanged until the toggle is turned off.
  static Future<bool> _showOrgName(bool isPurchase) async {
    final key =
        isPurchase ? 'org.show_org_name_purchase' : 'org.show_org_name_sales';
    try {
      final rows = await Supabase.instance.client
          .from('app_config')
          .select('value')
          .eq('key', key);
      for (final r in rows as List) {
        if ((r['value'] as String?) == 'false') return false; // explicitly off
      }
      return true; // unset or 'true' => show
    } catch (_) {
      return true; // never let a config read break printing
    }
  }

  /// Canonical short key for a voucher type, used to match the per-type logo
  /// selection saved in Admin Settings (org.logo_voucher_types). Keep these keys
  /// in sync with CompanyLogoSettings in the admin UI.
  static String _voucherKey(String label) {
    final l = label.toLowerCase();
    if (l.contains('sales return')) return 'sri';
    if (l.contains('purchase return')) return 'pri';
    if (l.contains('sales invoice')) return 'si';
    if (l.contains('purchase invoice')) return 'pi';
    if (l.contains('delivery')) return 'do';
    if (l.contains('grn') || l.contains('goods receipt')) return 'grn';
    if (l.contains('quotation')) return 'quotation';
    if (l.contains('sales order')) return 'so';
    if (l.contains('purchase order')) return 'po';
    if (l.contains('stock transfer')) return 'stock_transfer';
    return l.replaceAll(RegExp(r'[^a-z0-9]+'), '_');
  }

  /// Company logo for the voucher header, gated by:
  ///   org.show_logo_on_vouchers  (master toggle; default OFF/unset -> no logo)
  ///   org.logo_url               (the uploaded image)
  ///   org.logo_voucher_types     (comma-separated keys; unset row => all types)
  /// Returns null (no logo) unless the master toggle is on, a logo is uploaded,
  /// and this voucher type is selected. Never lets a config/image read break the
  /// print — any failure just prints without a logo.
  static Future<pw.ImageProvider?> _voucherLogo(String voucherTypeLabel) async {
    try {
      final rows = await Supabase.instance.client
          .from('app_config')
          .select('key,value')
          .inFilter('key', const [
            'org.show_logo_on_vouchers',
            'org.logo_url',
            'org.logo_voucher_types',
          ]);
      final cfg = <String, String?>{};
      for (final r in rows as List) {
        cfg[r['key'] as String] = r['value'] as String?;
      }
      if (cfg['org.show_logo_on_vouchers'] != 'true') return null;
      final url = cfg['org.logo_url'];
      if (url == null || url.isEmpty) return null;
      // Type selection: a present row lists the enabled keys (empty string =>
      // none). An absent row means the selection was never narrowed => all types.
      if (cfg.containsKey('org.logo_voucher_types')) {
        final raw = cfg['org.logo_voucher_types'] ?? '';
        final set = raw.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toSet();
        if (!set.contains(_voucherKey(voucherTypeLabel))) return null;
      }
      return await networkImage(url);
    } catch (_) {
      return null;
    }
  }

  /// Builds the download/title base: Party_Date_DocType
  /// e.g. "Ali ES_1 Aug 2026_Sales Invoice". Falls back to the voucher number
  /// when no party is on the document (e.g. stock transfers use branches).
  static String _fileBase(String type, String number, String? date,
      {String? party}) {
    final p = (party ?? '').trim();
    final d = (date ?? '').trim();
    final t = type.trim();
    final base = p.isNotEmpty
        ? [p, if (d.isNotEmpty) d, t].join('_')
        : [t, number.trim(), if (d.isNotEmpty) d].join('_');
    // keep filename-safe but readable characters (spaces and commas allowed)
    final clean = base.replaceAll(RegExp(r'[^A-Za-z0-9 _,\-\.]'), '').trim();
    return clean.isEmpty ? number : clean;
  }

  static bool get _isMobileWeb {
    final ua = html.window.navigator.userAgent.toLowerCase();
    return ua.contains('android') ||
        ua.contains('iphone') ||
        ua.contains('ipad') ||
        ua.contains('mobile');
  }

  /// One output path for every voucher PDF:
  ///   • Desktop: browser print preview (Print or Save-as-PDF, named [fileBase]).
  ///   • Mobile: the print preview cannot open, so DOWNLOAD the PDF directly —
  ///     sharePdf triggers the browser download / share sheet with the filename.
  static Future<void> _output(Uint8List bytes, String fileBase, {bool share = false}) async {
    // Print = preview only (no automatic download); Share = share sheet /
    // named save. See core/pdf/pdf_output.dart.
    if (share) {
      await sharePdf(bytes, '$fileBase.pdf');
    } else {
      await showPdf(bytes, '$fileBase.pdf');
    }
  }

  /// Bulk print: an empty document to append many vouchers to (generateBytes(into: doc)).
  static pw.Document newBatchDoc(String title) =>
      pw.Document(title: title, creator: 'Opstation ERP');

  /// Bulk print: show the combined document in the print preview.
  static Future<void> showBatch(pw.Document doc, String fileBase) async =>
      _output(await doc.save(), fileBase);

  static Future<void> printVoucher({
    bool share = false, // true = Share button: share sheet / save instead of print preview
    required String voucherNumber,
    required String voucherTypeLabel,
    required String orgName,
    String? branchName,
    String? date,
    String? customerOrSupplier,
    String? customerCode,
    String? customerAddress,
    String? customerContact,
    String? customerPhone,
    String? salespersonName,
    String? status,
    String? remarks,
    required List<VoucherLine> lines,
    List<VoucherLine>? focLines, // free-of-cost lines, rendered in their own block
    double? subtotal,
    double? discountTotal,
    double? gstTotal, // sales tax (quotations); printed only when given
    double? grandTotal,
    String? preparedBy,
    String? createdAt,
    String? approvedBy,
    String? approvedAt,
    String? approvedSignatureUrl,
    String? stampUrl,
    // Middle sign-off column. Defaults to a blank "Checked By" box; callers can
    // relabel it (e.g. 'Supervised By' for GRN) and supply a name/signature/stamp
    // so it prints like the Approved By column.
    String? checkedByLabel,
    String? checkedByName,
    String? checkedByAt,
    String? checkedBySignatureUrl,
    String? checkedByStampUrl,
    String? footerNote,
    Map<String, String>? relatedRefs, // e.g. {'SO #': 'SO-2026-0001', 'DO #': 'DO-...'}
    String? watermark, // optional diagonal page watermark, e.g. 'VOIDED'
    // Delivery Order, flow ON: every driver attempt (see DoDelivery.pdfAttempts).
    List<Map<String, dynamic>>? deliveryAttempts,
    VoucherAging? aging, // customer aging + balance grid in the footer (Sales Invoice setting)
  }) async {
    final isPurchase = _isPurchaseType(voucherTypeLabel);
    // Quotations keep their own per-print "Show company name" control, so the
    // org-level voucher toggle does not apply to them.
    final isQuotation = voucherTypeLabel.toLowerCase().contains('quotation');
    final effectiveOrg =
        (isQuotation || await _showOrgName(isPurchase)) ? orgName : '';
    final fileBase = _fileBase(voucherTypeLabel, voucherNumber, date,
        party: customerOrSupplier);
    final logoImage = await _voucherLogo(voucherTypeLabel);
    final doc = await _buildDoc(
      voucherNumber: voucherNumber, voucherTypeLabel: voucherTypeLabel,
      orgName: effectiveOrg, branchName: branchName, date: date,
      customerOrSupplier: customerOrSupplier, customerCode: customerCode,
      customerAddress: customerAddress, customerContact: customerContact, customerPhone: customerPhone,
      salespersonName: salespersonName,
      status: status, remarks: remarks, lines: lines, focLines: focLines,
      subtotal: subtotal, discountTotal: discountTotal, gstTotal: gstTotal, grandTotal: grandTotal,
      preparedBy: preparedBy, createdAt: createdAt,
      approvedBy: approvedBy, approvedAt: approvedAt,
      approvedSignatureUrl: approvedSignatureUrl, stampUrl: stampUrl,
      checkedByLabel: checkedByLabel, checkedByName: checkedByName, checkedByAt: checkedByAt,
      checkedBySignatureUrl: checkedBySignatureUrl, checkedByStampUrl: checkedByStampUrl,
      footerNote: footerNote, relatedRefs: relatedRefs,
      watermark: watermark, docTitle: fileBase, logoImage: logoImage,
      deliveryAttempts: deliveryAttempts, aging: aging,
    );
    await _output(await doc.save(), fileBase, share: share);
  }

  /// Stock transfer voucher (internal branch-to-branch; no pricing). Includes an
  /// audit trail: generated / dispatched / approved with who + when.
  static Future<void> printStockTransfer({
    required String voucherNumber,
    required String orgName,
    required String fromBranch,
    required String toBranch,
    String? date,
    String? notes,
    String? status,
    required List<Map<String, dynamic>> items,
    String? generatedBy, String? generatedAt,
    String? dispatchedBy, String? dispatchedAt,
    String? approvedBy, String? approvedAt,
    String? watermark, // e.g. 'VOIDED' / 'CANCELLED'
  }) async {
    final fileBase = _fileBase('Stock Transfer', voucherNumber, date,
        party: '$fromBranch to $toBranch');
    final logoImage = await _voucherLogo('Stock Transfer');
    final doc = pw.Document(title: fileBase, author: orgName);

    pw.Widget kv(String k, String v) => pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
          pw.Text(k, style: const pw.TextStyle(fontSize: 8, color: _muted)),
          pw.SizedBox(height: 2),
          pw.Text(v, style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold)),
        ]);

    pw.Widget auditLine(String label, String? who, String? when) {
      if (who == null || who.isEmpty) return pw.SizedBox();
      return pw.Padding(
        padding: const pw.EdgeInsets.only(bottom: 4),
        child: pw.Row(children: [
          pw.SizedBox(width: 110, child: pw.Text(label, style: const pw.TextStyle(fontSize: 9, color: _muted))),
          pw.Expanded(child: pw.Text('$who${when != null && when.isNotEmpty ? '    |    $when' : ''}', style: const pw.TextStyle(fontSize: 10))),
        ]),
      );
    }

    final totalQty = items.fold<double>(0, (s, it) => s + ((it['qty'] as num?)?.toDouble() ?? 0));

    doc.addPage(pw.Page(
      pageTheme: pw.PageTheme(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.all(28),
        buildForeground: (watermark == null || watermark.isEmpty)
            ? null
            : (ctx) => _watermarkLayer(watermark),
      ),
      build: (ctx) => pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
        pw.Row(mainAxisAlignment: pw.MainAxisAlignment.spaceBetween, crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
          pw.Row(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
            if (logoImage != null) ...[
              pw.Container(height: 40, constraints: const pw.BoxConstraints(maxWidth: 130),
                  child: pw.Image(logoImage, fit: pw.BoxFit.contain, alignment: pw.Alignment.centerLeft)),
              pw.SizedBox(width: 10),
            ],
            pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
              if (orgName.isNotEmpty) pw.Text(orgName, style: pw.TextStyle(fontSize: 15, fontWeight: pw.FontWeight.bold)),
              pw.SizedBox(height: 2),
              pw.Text('STOCK TRANSFER', style: pw.TextStyle(fontSize: 11, color: _accent, fontWeight: pw.FontWeight.bold, letterSpacing: 1)),
            ]),
          ]),
          pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.end, children: [
            pw.Text(voucherNumber, style: pw.TextStyle(fontSize: 14, fontWeight: pw.FontWeight.bold)),
            if (date != null) pw.Text(date, style: const pw.TextStyle(fontSize: 10, color: _muted)),
            if (status != null && status.isNotEmpty) pw.Text(status.toUpperCase(), style: const pw.TextStyle(fontSize: 9, color: _muted)),
          ]),
        ]),
        pw.SizedBox(height: 8),
        pw.Divider(color: _border),
        pw.SizedBox(height: 8),
        pw.Container(
          padding: const pw.EdgeInsets.all(10),
          decoration: pw.BoxDecoration(color: _bg, borderRadius: pw.BorderRadius.circular(6)),
          child: pw.Row(children: [
            pw.Expanded(child: kv('From Branch', fromBranch)),
            pw.SizedBox(width: 20),
            pw.Text('->', style: const pw.TextStyle(fontSize: 14, color: _muted)),
            pw.SizedBox(width: 20),
            pw.Expanded(child: kv('To Branch', toBranch)),
          ]),
        ),
        pw.SizedBox(height: 14),
        pw.Table(
          border: pw.TableBorder.all(color: _border, width: 0.9),
          columnWidths: {0: const pw.FlexColumnWidth(5), 1: const pw.FlexColumnWidth(2), 2: const pw.FlexColumnWidth(2)},
          children: [
            pw.TableRow(decoration: const pw.BoxDecoration(color: _bg), children: [
              _stCell('Product', header: true),
              _stCell('UOM', header: true),
              _stCell('Quantity', header: true, align: pw.TextAlign.right),
            ]),
            ...items.map((it) {
              final sku = (it['sku'] as String?) ?? '';
              return pw.TableRow(children: [
                _stCell('${it['product'] ?? ''}${sku.isNotEmpty ? '  ($sku)' : ''}'),
                _stCell('${it['uom'] ?? ''}'),
                _stCell(_stNum((it['qty'] as num?)?.toDouble() ?? 0), align: pw.TextAlign.right),
              ]);
            }),
          ],
        ),
        pw.SizedBox(height: 6),
        pw.Align(alignment: pw.Alignment.centerRight, child: pw.Text('Total quantity: ${_stNum(totalQty)}', style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold))),
        if (notes != null && notes.isNotEmpty) ...[
          pw.SizedBox(height: 12),
          pw.Text('Notes', style: const pw.TextStyle(fontSize: 9, color: _muted)),
          pw.Text(notes, style: const pw.TextStyle(fontSize: 10)),
        ],
        pw.SizedBox(height: 18),
        pw.Container(
          width: double.infinity,
          padding: const pw.EdgeInsets.all(10),
          decoration: pw.BoxDecoration(border: pw.Border.all(color: _border, width: 0.9), borderRadius: pw.BorderRadius.circular(6)),
          child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
            pw.Text('AUDIT TRAIL', style: pw.TextStyle(fontSize: 9, color: _muted, fontWeight: pw.FontWeight.bold, letterSpacing: 0.5)),
            pw.SizedBox(height: 6),
            auditLine('Generated by', generatedBy, generatedAt),
            auditLine('Dispatched by', dispatchedBy, dispatchedAt),
            auditLine('Approved by', approvedBy, approvedAt),
          ]),
        ),
      ]),
    ));

    await _output(await doc.save(), fileBase);
  }

  static pw.Widget _stCell(String s, {bool header = false, pw.TextAlign align = pw.TextAlign.left}) => pw.Padding(
        padding: const pw.EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: pw.Text(s, textAlign: align, style: pw.TextStyle(fontSize: header ? 9 : 10, fontWeight: header ? pw.FontWeight.bold : pw.FontWeight.normal, color: header ? _muted : PdfColors.black)),
      );

  static String _stNum(double v) => _n4(v);

  /// Up to 4 decimals, trailing zeros trimmed, with thousands separators —
  /// used for quantities, unit prices and totals so fractional values are not
  /// rounded away on the printed voucher.
  static final NumberFormat _num4 = NumberFormat('#,##0.####');
  static String _n4(num? v) => _num4.format((v ?? 0).toDouble());

  static Future<Uint8List> generateBytes({
    required String voucherNumber,
    required String voucherTypeLabel,
    required String orgName,
    String? branchName,
    String? date,
    String? customerOrSupplier,
    String? customerCode,
    String? customerAddress,
    String? customerContact,
    String? customerPhone,
    String? salespersonName,
    String? status,
    String? remarks,
    required List<VoucherLine> lines,
    List<VoucherLine>? focLines, // free-of-cost lines, rendered in their own block
    double? subtotal,
    double? discountTotal,
    double? gstTotal, // sales tax (quotations); printed only when given
    double? grandTotal,
    String? preparedBy,
    String? createdAt,
    String? approvedBy,
    String? approvedAt,
    String? approvedSignatureUrl,
    String? stampUrl,
    // Middle sign-off column. Defaults to a blank "Checked By" box; callers can
    // relabel it (e.g. 'Supervised By' for GRN) and supply a name/signature/stamp
    // so it prints like the Approved By column.
    String? checkedByLabel,
    String? checkedByName,
    String? checkedByAt,
    String? checkedBySignatureUrl,
    String? checkedByStampUrl,
    String? footerNote,
    Map<String, String>? relatedRefs,
    String? watermark, // optional diagonal page watermark, e.g. 'VOIDED'
    // Delivery Order, flow ON: every driver attempt (see DoDelivery.pdfAttempts).
    List<Map<String, dynamic>>? deliveryAttempts,
    VoucherAging? aging,
    pw.Document? into, // bulk print: append to this document; the returned bytes are then empty
  }) async {
    final isPurchase = _isPurchaseType(voucherTypeLabel);
    final isQuotation = voucherTypeLabel.toLowerCase().contains('quotation');
    final effectiveOrg =
        (isQuotation || await _showOrgName(isPurchase)) ? orgName : '';
    final fileBase = _fileBase(voucherTypeLabel, voucherNumber, date,
        party: customerOrSupplier);
    final logoImage = await _voucherLogo(voucherTypeLabel);
    final doc = await _buildDoc(
      voucherNumber: voucherNumber, voucherTypeLabel: voucherTypeLabel,
      orgName: effectiveOrg, branchName: branchName, date: date,
      customerOrSupplier: customerOrSupplier, customerCode: customerCode,
      customerAddress: customerAddress, customerContact: customerContact, customerPhone: customerPhone,
      salespersonName: salespersonName,
      status: status, remarks: remarks, lines: lines, focLines: focLines,
      subtotal: subtotal, discountTotal: discountTotal, gstTotal: gstTotal, grandTotal: grandTotal,
      preparedBy: preparedBy, createdAt: createdAt,
      approvedBy: approvedBy, approvedAt: approvedAt,
      approvedSignatureUrl: approvedSignatureUrl, stampUrl: stampUrl,
      checkedByLabel: checkedByLabel, checkedByName: checkedByName, checkedByAt: checkedByAt,
      checkedBySignatureUrl: checkedBySignatureUrl, checkedByStampUrl: checkedByStampUrl,
      footerNote: footerNote, relatedRefs: relatedRefs,
      watermark: watermark, docTitle: fileBase, logoImage: logoImage,
      deliveryAttempts: deliveryAttempts, aging: aging, into: into,
    );
    if (into != null) return Uint8List(0);
    return doc.save();
  }

  static Future<pw.Document> _buildDoc({
    required String voucherNumber,
    required String voucherTypeLabel,
    required String orgName,
    String? branchName,
    String? date,
    String? customerOrSupplier,
    String? customerCode,
    String? customerAddress,
    String? customerContact,
    String? customerPhone,
    String? salespersonName,
    String? status,
    String? remarks,
    required List<VoucherLine> lines,
    List<VoucherLine>? focLines, // free-of-cost lines, rendered in their own block
    double? subtotal,
    double? discountTotal,
    double? gstTotal, // sales tax (quotations); printed only when given
    double? grandTotal,
    String? preparedBy,
    String? createdAt,
    String? approvedBy,
    String? approvedAt,
    String? approvedSignatureUrl,
    String? stampUrl,
    // Middle sign-off column. Defaults to a blank "Checked By" box; callers can
    // relabel it (e.g. 'Supervised By' for GRN) and supply a name/signature/stamp
    // so it prints like the Approved By column.
    String? checkedByLabel,
    String? checkedByName,
    String? checkedByAt,
    String? checkedBySignatureUrl,
    String? checkedByStampUrl,
    String? footerNote,
    Map<String, String>? relatedRefs,
    String? watermark, // optional diagonal page watermark, e.g. 'VOIDED'
    List<Map<String, dynamic>>? deliveryAttempts,
    VoucherAging? aging,
    String? docTitle,
    pw.ImageProvider? logoImage, // optional company logo in the header band
    pw.Document? into, // append the pages to this document instead of starting a new one (bulk print)
  }) async {
    // Proof photos per attempt (capped so a long history stays printable).
    final attemptImgs = <List<pw.ImageProvider>>[];
    var imgBudget = 12;
    for (final at in (deliveryAttempts ?? const <Map<String, dynamic>>[])) {
      final imgs = <pw.ImageProvider>[];
      for (final u in ((at['photos'] as List?) ?? const []).cast<String>()) {
        if (imgBudget <= 0) break;
        try { imgs.add(await networkImage(u)); imgBudget--; } catch (_) {}
      }
      attemptImgs.add(imgs);
    }
    final doc = into ?? pw.Document(
      title: docTitle,
      author: preparedBy,
      creator: 'Opstation ERP',
    );
    final showTotals = subtotal != null || discountTotal != null || grandTotal != null;
    final hasMoney = lines.any((l) => l.unitPrice != null || l.lineTotal != null);
    final isPurchase = _isPurchaseType(voucherTypeLabel);
    final showOrg = orgName.trim().isNotEmpty;

    // Approver for the "Approved By" signature column. Prefer structured params;
    // otherwise lift them out of a "Approved by <name> on <time>" footer note.
    String? apName = approvedBy;
    String? apTime = approvedAt;
    String? residualFooter = footerNote;
    // Lift an "Approved by <name> on <time>" line out of the footer note (it can
    // sit anywhere — e.g. appended after custom terms) into the Approved By
    // signature column, leaving the remaining note lines as the footer.
    if (apName == null && footerNote != null && footerNote.contains('Approved by ')) {
      final kept = <String>[];
      for (final ln in footerNote.split('\n')) {
        final m = RegExp(r'^Approved by (.+?) on (.+)$').firstMatch(ln.trim());
        if (m != null && apName == null) {
          apName = m.group(1);
          apTime = m.group(2);
        } else {
          kept.add(ln);
        }
      }
      final rest = kept.join('\n').trim();
      residualFooter = rest.isEmpty ? null : rest;
    }

    // Fetch the reviewer signature + org stamp (if any) for the Approved By box.
    pw.ImageProvider? sigImg;
    pw.ImageProvider? stampImg;
    if (approvedSignatureUrl != null && approvedSignatureUrl.isNotEmpty) {
      try { sigImg = await networkImage(approvedSignatureUrl); } catch (_) {}
    }
    if (stampUrl != null && stampUrl.isNotEmpty) {
      try { stampImg = await networkImage(stampUrl); } catch (_) {}
    }

    // Signature + stamp for the middle (Checked By / Supervised By) column.
    pw.ImageProvider? checkedSigImg;
    pw.ImageProvider? checkedStampImg;
    if (checkedBySignatureUrl != null && checkedBySignatureUrl.isNotEmpty) {
      try { checkedSigImg = await networkImage(checkedBySignatureUrl); } catch (_) {}
    }
    if (checkedByStampUrl != null && checkedByStampUrl.isNotEmpty) {
      try { checkedStampImg = await networkImage(checkedByStampUrl); } catch (_) {}
    }

    // Pre-render any Urdu/Arabic lines in the remarks and terms/footer as
    // browser-shaped images (the pdf package can't join Arabic script, so
    // pw.Text shows tofu boxes). Latin lines stay as selectable text.
    pw.Widget? remarksImg;
    if (remarks != null && remarks.isNotEmpty && hasArabicScript(remarks)) {
      remarksImg = await rtlNoteImage(remarks, 531,
          fontSizePt: 11, colorHex: '#000000', align: 'right', bold: false);
    }
    final footerLineWidgets = <pw.Widget>[];
    if (residualFooter != null && residualFooter.isNotEmpty) {
      for (final ln in residualFooter.split('\n')) {
        final t = ln.trim();
        if (t.isEmpty) continue;
        if (hasArabicScript(t)) {
          final img = await rtlNoteImage(t, 529,
              fontSizePt: 9.5, colorHex: '#616161', align: 'right', bold: false);
          footerLineWidgets.add(pw.Padding(
            padding: const pw.EdgeInsets.only(bottom: 3),
            child: img ??
                pw.Text(t,
                    style: pw.TextStyle(fontSize: 9.5, color: PdfColors.grey800, lineSpacing: 1.2)),
          ));
        } else {
          footerLineWidgets.add(pw.Padding(
            padding: const pw.EdgeInsets.only(bottom: 3),
            child: pw.Text(t,
                style: pw.TextStyle(fontSize: 9.5, color: PdfColors.grey800, lineSpacing: 1.2)),
          ));
        }
      }
    }

    doc.addPage(pw.MultiPage(
      pageTheme: pw.PageTheme(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.fromLTRB(24, 18, 24, 18),
        buildForeground: (watermark == null || watermark.isEmpty)
            ? null
            : (ctx) => _watermarkLayer(watermark),
      ),
      header: (ctx) => ctx.pageNumber == 1
          ? pw.SizedBox.shrink()
          : pw.Padding(
              padding: const pw.EdgeInsets.only(bottom: 8),
              child: pw.Column(children: [
                pw.Row(mainAxisAlignment: pw.MainAxisAlignment.spaceBetween, children: [
                  pw.Text(orgName, style: pw.TextStyle(fontSize: 9.5, color: _muted)),
                  pw.Text('$voucherTypeLabel  $voucherNumber  (continued)',
                      style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold)),
                ]),
                pw.SizedBox(height: 4),
                pw.Divider(height: 1, thickness: 0.6, color: PdfColors.grey500),
              ]),
            ),
      footer: (ctx) => pw.Padding(
        padding: const pw.EdgeInsets.only(top: 8),
        child: pw.Row(mainAxisAlignment: pw.MainAxisAlignment.spaceBetween, children: [
          // The voucher reference sits on every page so a loose sheet can be matched to its voucher.
          pw.Text('$voucherTypeLabel $voucherNumber   ·   Page ${ctx.pageNumber} of ${ctx.pagesCount}',
              style: pw.TextStyle(fontSize: 9, color: _muted, fontWeight: pw.FontWeight.bold)),
          pw.Text('Generated ${DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.now())}',
              style: pw.TextStyle(fontSize: 9, color: _muted)),
        ]),
      ),
      build: (ctx) => [
        // ── Header band ────────────────────────────────────────────────
        pw.Container(
          padding: const pw.EdgeInsets.all(11),
          decoration: pw.BoxDecoration(color: _bg, borderRadius: pw.BorderRadius.circular(8)),
          child: pw.Row(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
            if (logoImage != null) ...[
              pw.Container(
                height: 46, constraints: const pw.BoxConstraints(maxWidth: 150),
                child: pw.Image(logoImage, fit: pw.BoxFit.contain, alignment: pw.Alignment.centerLeft),
              ),
              pw.SizedBox(width: 12),
            ],
            pw.Expanded(
              child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
                // Company name only. Branch is shown once, in the meta grid below.
                if (showOrg)
                  pw.Text(orgName, style: pw.TextStyle(fontSize: 18, fontWeight: pw.FontWeight.bold)),
              ]),
            ),
            pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.end, children: [
              // When the company name is hidden the left header is blank, so
              // enlarge the doc-type title to anchor the header.
              pw.Text(voucherTypeLabel.toUpperCase(),
                  style: pw.TextStyle(
                      fontSize: showOrg ? 11 : 28,
                      color: _muted, fontWeight: pw.FontWeight.bold, letterSpacing: 1.2)),
              pw.SizedBox(height: 4),
              pw.Text(voucherNumber, style: pw.TextStyle(fontSize: 20, fontWeight: pw.FontWeight.bold, color: _accent)),
              if (status != null) ...[
                pw.SizedBox(height: 4),
                pw.Text(status, style: pw.TextStyle(fontSize: 10, color: _muted)),
              ],
            ]),
          ]),
        ),

        pw.SizedBox(height: 9),

        // ── Party + document details ─────────────────────────────────────
        // One framed block: who it is for (left) and the document's facts
        // (right, label/value rows). Replaces the three stacked boxes.
        _partyAndDetails(
          isPurchase: isPurchase,
          docLabel: voucherTypeLabel,
          party: customerOrSupplier,
          partyCode: customerCode,
          address: customerAddress,
          contact: customerContact,
          phone: customerPhone,
          details: [
            if (date != null) MapEntry('Date', date),
            if (branchName != null) MapEntry('Branch', branchName),
            if (salespersonName != null) MapEntry('Salesperson', salespersonName),
            ...?relatedRefs?.entries,
          ],
        ),

        if (remarks != null && remarks.isNotEmpty) ...[
          pw.SizedBox(height: 6),
          pw.Container(
            padding: const pw.EdgeInsets.all(8),
            decoration: pw.BoxDecoration(border: pw.Border.all(color: _border, width: 1.1), borderRadius: pw.BorderRadius.circular(6)),
            child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
              pw.Text('REMARKS', style: pw.TextStyle(fontSize: 8, color: _muted, fontWeight: pw.FontWeight.bold, letterSpacing: 0.8)),
              pw.SizedBox(height: 4),
              remarksImg ?? pw.Text(remarks, style: pw.TextStyle(fontSize: 11)),
            ]),
          ),
        ],

        pw.SizedBox(height: 9),

        // ── Line items ─────────────────────────────────────────────────
        _itemsTable(lines, hasMoney, challanOrder: voucherTypeLabel == 'Delivery Order'),

        // ── Free of Cost items (qty only, no value) ────────────────────
        if (focLines != null && focLines.isNotEmpty) ...[
          pw.SizedBox(height: 14),
          pw.Row(children: [
            pw.Text('Free of Cost Items', style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold, color: PdfColors.teal800)),
            pw.SizedBox(width: 6),
            pw.Text('(FOC)', style: pw.TextStyle(fontSize: 9, color: _muted)),
          ]),
          pw.SizedBox(height: 4),
          _itemsTable(focLines, false, challanOrder: voucherTypeLabel == 'Delivery Order'),
        ],

        // ── Total quantity (all lines, paid + FOC) ─────────────────────
        pw.SizedBox(height: 6),
        pw.Align(
          alignment: pw.Alignment.centerRight,
          child: pw.Text(
            'Total Quantity: ' + _stNum(lines.fold<double>(0, (s, l) => s + l.qty) + (focLines?.fold<double>(0, (s, l) => s + l.qty) ?? 0)),
            style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold),
          ),
        ),

        // ── Totals ─────────────────────────────────────────────────────
        if (showTotals) ...[
          pw.SizedBox(height: 12),
          pw.Align(
            alignment: pw.Alignment.centerRight,
            child: pw.Container(
              width: 220,
              padding: const pw.EdgeInsets.all(8),
              decoration: pw.BoxDecoration(border: pw.Border.all(color: _border, width: 1.1), borderRadius: pw.BorderRadius.circular(6)),
              child: pw.Column(children: [
                if (subtotal != null) _totalRow('Subtotal', _n4(subtotal)),
                if (discountTotal != null && discountTotal > 0)
                  _totalRow('Discount', '- ${_n4(discountTotal)}', color: PdfColors.orange),
                if (gstTotal != null && gstTotal > 0) _totalRow('GST', '+ ${_n4(gstTotal)}'),
                if (grandTotal != null) ...[
                  pw.Divider(color: _border, height: 8),
                  _totalRow('Grand Total', _n4(grandTotal), bold: true),
                ],
              ]),
            ),
          ),
        ],

        // ── Delivery details (Delivery Order, delivery flow ON) ────────
        if (deliveryAttempts != null && deliveryAttempts.isNotEmpty) ...[
          pw.SizedBox(height: 10),
          pw.Text('DELIVERY DETAILS', style: pw.TextStyle(fontSize: 8, color: _muted, fontWeight: pw.FontWeight.bold, letterSpacing: 0.8)),
          for (var i = 0; i < deliveryAttempts.length; i++)
            _deliveryAttemptBox(deliveryAttempts[i], i < attemptImgs.length ? attemptImgs[i] : const []),
        ],

        // ── Signature blocks ───────────────────────────────────────────
        pw.SizedBox(height: 14),
        pw.Row(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
          _signatureBlock('Prepared By', preparedBy, sub: createdAt),
          _signatureBlock(checkedByLabel ?? 'Checked By', checkedByName, sub: checkedByAt, signature: checkedSigImg, stamp: checkedStampImg),
          _signatureBlock('Approved By', apName, sub: apTime, signature: sigImg, stamp: stampImg),
        ]),

        // ── Terms & Conditions / Additional Information ────────────────
        if (residualFooter != null && residualFooter.isNotEmpty) ...[
          pw.SizedBox(height: 10),
          pw.Container(
            width: double.infinity,
            padding: const pw.EdgeInsets.all(9),
            decoration: pw.BoxDecoration(
              color: _bg,
              border: pw.Border.all(color: _border, width: 1.1),
              borderRadius: pw.BorderRadius.circular(6),
            ),
            child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
              pw.Row(children: [
                pw.Container(width: 3, height: 11,
                    decoration: pw.BoxDecoration(color: _accent, borderRadius: pw.BorderRadius.circular(2))),
                pw.SizedBox(width: 6),
                pw.Text('TERMS & CONDITIONS / ADDITIONAL INFORMATION',
                    style: pw.TextStyle(fontSize: 8, color: _muted, fontWeight: pw.FontWeight.bold, letterSpacing: 0.8)),
              ]),
              pw.SizedBox(height: 7),
              ...footerLineWidgets,
            ]),
          ),
        ],

        // ── Customer aging + balance (Sales Invoice, when the setting is ON) ──
        if (aging != null) ...[
          pw.SizedBox(height: 10),
          _agingGrid(aging),
        ],
      ],
    ));

    return doc;
  }

  /// Customer aging buckets and current balance, as a bordered grid.
  static pw.Widget _agingGrid(VoucherAging a) {
    pw.Widget head(String t) => pw.Container(
          color: _bg,
          padding: const pw.EdgeInsets.symmetric(horizontal: 5, vertical: 4),
          alignment: pw.Alignment.center,
          child: pw.Text(t, style: pw.TextStyle(fontSize: 8, color: _label, fontWeight: pw.FontWeight.bold, letterSpacing: 0.3)),
        );
    pw.Widget val(double v, {bool strong = false}) => pw.Container(
          padding: const pw.EdgeInsets.symmetric(horizontal: 5, vertical: 5),
          alignment: pw.Alignment.center,
          child: pw.Text(_n4(v), style: pw.TextStyle(fontSize: strong ? 11 : 10, fontWeight: pw.FontWeight.bold)),
        );
    return pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
      pw.Text('CUSTOMER AGING  ·  as of ${a.asOf}',
          style: pw.TextStyle(fontSize: 8, color: _label, fontWeight: pw.FontWeight.bold, letterSpacing: 0.8)),
      pw.SizedBox(height: 3),
      pw.Table(
        border: pw.TableBorder.all(color: _border, width: 0.9),
        children: [
          pw.TableRow(children: [
            head('CURRENT (0-30)'), head('31-60 DAYS'), head('61-90 DAYS'), head('91-120 DAYS'), head('120+ DAYS'), head('CURRENT BALANCE'),
          ]),
          pw.TableRow(children: [
            val(a.cur), val(a.b1), val(a.b2), val(a.b3), val(a.b4), val(a.balance, strong: true),
          ]),
        ],
      ),
    ]);
  }

  /// A sign-off column: underlined label, the signer's name, and an optional
  /// small timestamp under the name.
  static pw.Widget _signatureBlock(String label, String? name, {String? sub, pw.ImageProvider? signature, pw.ImageProvider? stamp}) {
    return pw.Expanded(
      child: pw.Padding(
        padding: const pw.EdgeInsets.symmetric(horizontal: 8),
        child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.center, children: [
          // Signature + stamp sit just above the sign-off line. The fixed height
          // keeps all three columns' lines aligned, signed or not.
          pw.Container(
            height: 28,
            alignment: pw.Alignment.center,
            child: (signature == null && stamp == null)
                ? pw.SizedBox()
                : pw.Stack(alignment: pw.Alignment.center, children: [
                    if (stamp != null) pw.Opacity(opacity: 0.9, child: pw.Image(stamp, height: 34)),
                    if (signature != null) pw.Image(signature, height: 26),
                  ]),
          ),
          pw.Container(
            width: double.infinity,
            decoration: pw.BoxDecoration(border: pw.Border(top: pw.BorderSide(color: _muted))),
            padding: const pw.EdgeInsets.only(top: 4),
            child: pw.Column(children: [
              pw.Text(label,
                  style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, decoration: pw.TextDecoration.underline)),
              pw.SizedBox(height: 4),
              pw.Text(name ?? ' ', style: pw.TextStyle(fontSize: 11, color: _muted)),
              if (sub != null && sub.trim().isNotEmpty) ...[
                pw.SizedBox(height: 2),
                pw.Text(sub, style: pw.TextStyle(fontSize: 8, color: _muted)),
              ],
            ]),
          ),
        ]),
      ),
    );
  }

  /// One driver attempt on a Delivery Order: facts, GPS links, reason, note, photos.
  static pw.Widget _deliveryAttemptBox(Map<String, dynamic> a, List<pw.ImageProvider> imgs) {
    final status = a['status'] as String? ?? 'pending';
    final accent = status == 'delivered' ? PdfColors.green700 : (status == 'failed' ? PdfColors.red700 : _muted);
    final fields = ((a['fields'] as List?) ?? const []).cast<List>();
    final links = ((a['links'] as List?) ?? const []).cast<List>();
    final reason = a['reason'] as String?;
    final note = a['note'] as String?;
    pw.Widget kv(String k, String v) => pw.Container(
          width: 118,
          margin: const pw.EdgeInsets.only(right: 8, bottom: 5),
          child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
            pw.Text(k.toUpperCase(), style: pw.TextStyle(fontSize: 6.5, color: _muted, fontWeight: pw.FontWeight.bold, letterSpacing: 0.5)),
            pw.SizedBox(height: 1),
            pw.Text(v, style: pw.TextStyle(fontSize: 9.5, fontWeight: pw.FontWeight.bold)),
          ]),
        );
    return pw.Container(
      margin: const pw.EdgeInsets.only(top: 5),
      padding: const pw.EdgeInsets.fromLTRB(9, 6, 9, 3),
      decoration: pw.BoxDecoration(
        border: pw.Border(left: pw.BorderSide(color: accent, width: 2.5), top: pw.BorderSide(color: _border, width: 1.0), right: pw.BorderSide(color: _border, width: 1.0), bottom: pw.BorderSide(color: _border, width: 1.0)),
      ),
      child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
        pw.Text('${a['title'] ?? ''}${(a['when'] ?? '').toString().isEmpty ? '' : '   ·   ${a['when']}'}',
            style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, color: accent)),
        pw.SizedBox(height: 5),
        pw.Wrap(children: [for (final f in fields) kv('${f[0]}', '${f[1]}')]),
        if (links.isNotEmpty)
          pw.Wrap(children: [
            for (final l in links)
              pw.Container(
                margin: const pw.EdgeInsets.only(right: 14, bottom: 5),
                child: pw.Row(mainAxisSize: pw.MainAxisSize.min, children: [
                  pw.Text('${l[0]}: ', style: pw.TextStyle(fontSize: 8.5, color: _muted)),
                  pw.UrlLink(
                    destination: '${l[2]}',
                    child: pw.Text('${l[1]}', style: pw.TextStyle(fontSize: 9.5, fontWeight: pw.FontWeight.bold, color: PdfColors.blue800, decoration: pw.TextDecoration.underline)),
                  ),
                ]),
              ),
          ]),
        if (reason != null && reason.isNotEmpty)
          pw.Padding(padding: const pw.EdgeInsets.only(bottom: 4), child: pw.Text('Reason: $reason', style: pw.TextStyle(fontSize: 9.5, color: PdfColors.red700))),
        if (note != null && note.isNotEmpty)
          pw.Padding(padding: const pw.EdgeInsets.only(bottom: 4), child: pw.Text('Driver note: $note', style: pw.TextStyle(fontSize: 9, color: _muted))),
        if (imgs.isNotEmpty)
          pw.Padding(
            padding: const pw.EdgeInsets.only(top: 2, bottom: 4),
            child: pw.Wrap(children: [
              for (final im in imgs)
                pw.Container(
                  margin: const pw.EdgeInsets.only(right: 6, bottom: 4),
                  child: pw.ClipRRect(horizontalRadius: 4, verticalRadius: 4, child: pw.Image(im, width: 105, height: 78, fit: pw.BoxFit.cover)),
                ),
            ]),
          ),
      ]),
    );
  }

  static pw.Widget _partyAndDetails({
    required bool isPurchase,
    String docLabel = '',
    String? party,
    String? partyCode,
    String? address,
    String? contact,
    String? phone,
    required List<MapEntry<String, String>> details,
  }) {
    bool has(String? v) => v != null && v.trim().isNotEmpty;
    pw.Widget caption(String t) => pw.Row(children: [
          pw.Container(width: 3, height: 9, color: _accent),
          pw.SizedBox(width: 5),
          pw.Text(t, style: pw.TextStyle(fontSize: 7.5, color: _muted, fontWeight: pw.FontWeight.bold, letterSpacing: 1)),
        ]);

    final detailsCol = pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
      // Only invoices say "Invoice details"; a price offer, quotation or order
      // must not be mistaken for an invoice.
      caption(isPurchase
          ? 'DOCUMENT'
          : (docLabel.toLowerCase().contains('invoice')
              ? 'INVOICE DETAILS'
              : (docLabel.toLowerCase().contains('price offer') ? 'OFFER DETAILS' : 'DETAILS'))),
      pw.SizedBox(height: 5),
      for (var i = 0; i < details.length; i++)
        pw.Container(
          padding: const pw.EdgeInsets.symmetric(vertical: 3.5),
          decoration: i == details.length - 1
              ? null
              : const pw.BoxDecoration(border: pw.Border(bottom: pw.BorderSide(color: _border, width: 1.0))),
          child: pw.Row(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
            pw.SizedBox(width: 78, child: pw.Text(details[i].key, style: pw.TextStyle(fontSize: 9.5, color: _label, fontWeight: pw.FontWeight.bold))),
            pw.Expanded(
              child: details[i].key == 'Location'
                  // Coordinates open in Google Maps when the PDF is viewed.
                  ? pw.UrlLink(
                      destination: 'https://www.google.com/maps/search/?api=1&query=${details[i].value.replaceAll(' ', '')}',
                      child: pw.Text(details[i].value, textAlign: pw.TextAlign.right,
                          style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, color: PdfColors.blue800, decoration: pw.TextDecoration.underline)))
                  : pw.Text(details[i].value, textAlign: pw.TextAlign.right,
                      style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold)),
            ),
          ]),
        ),
    ]);

    // No customer/supplier (e.g. stock documents): details only, in a row.
    if (!has(party)) {
      if (details.isEmpty) return pw.SizedBox.shrink();
      return pw.Container(
        padding: const pw.EdgeInsets.all(9),
        decoration: pw.BoxDecoration(border: pw.Border.all(color: _border, width: 1.1), borderRadius: pw.BorderRadius.circular(6)),
        child: pw.Row(children: [for (final e in details) _metaCell(e.key, e.value)]),
      );
    }

    // Party details as a labelled grid, values in bold.
    final partyWord = isPurchase ? 'Supplier' : 'Customer';
    final partyRows = <MapEntry<String, String>>[
      MapEntry(partyWord, party!),
      if (has(partyCode)) MapEntry('$partyWord code', partyCode!),
      if (has(address)) MapEntry('Address', address!),
      if (has(contact)) MapEntry('Attn', contact!),
      if (has(phone)) MapEntry('Phone', phone!),
    ];
    final partyCol = pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
      caption(isPurchase
          ? 'SUPPLIER'
          : (docLabel.toLowerCase().contains('price offer') || docLabel.toLowerCase().contains('quotation')
              ? 'PREPARED FOR'
              : 'BILL TO')),
      pw.SizedBox(height: 6),
      pw.Table(
        border: pw.TableBorder.all(color: _border, width: 0.9),
        columnWidths: {0: const pw.FixedColumnWidth(66), 1: const pw.FlexColumnWidth(1)},
        children: [
          for (var i = 0; i < partyRows.length; i++)
            pw.TableRow(children: [
              pw.Container(
                color: _bg,
                padding: const pw.EdgeInsets.symmetric(horizontal: 5, vertical: 3.5),
                child: pw.Text(partyRows[i].key.toUpperCase(),
                    style: pw.TextStyle(fontSize: 7.5, color: _label, fontWeight: pw.FontWeight.bold, letterSpacing: 0.5)),
              ),
              pw.Padding(
                padding: const pw.EdgeInsets.symmetric(horizontal: 6, vertical: 3.5),
                child: pw.Text(partyRows[i].value,
                    style: pw.TextStyle(fontSize: i == 0 ? 12 : 10, fontWeight: pw.FontWeight.bold, lineSpacing: 1.3)),
              ),
            ]),
        ],
      ),
    ]);

    return pw.Container(
      decoration: pw.BoxDecoration(border: pw.Border.all(color: _border, width: 1.1), borderRadius: pw.BorderRadius.circular(6)),
      child: pw.Table(
        border: const pw.TableBorder(verticalInside: pw.BorderSide(color: _border, width: 1.0)),
        columnWidths: details.isEmpty
            ? {0: const pw.FlexColumnWidth(1)}
            : {0: const pw.FlexColumnWidth(11), 1: const pw.FlexColumnWidth(9)},
        children: [
          pw.TableRow(verticalAlignment: pw.TableCellVerticalAlignment.top, children: [
            pw.Padding(padding: const pw.EdgeInsets.fromLTRB(11, 9, 11, 10), child: partyCol),
            if (details.isNotEmpty) pw.Padding(padding: const pw.EdgeInsets.fromLTRB(11, 9, 11, 8), child: detailsCol),
          ]),
        ],
      ),
    );
  }

  static pw.Widget _metaCell(String label, String value, {String? sub}) {
    return pw.Expanded(
      child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
        pw.Text(label.toUpperCase(),
            style: pw.TextStyle(fontSize: 8, color: _muted, fontWeight: pw.FontWeight.bold, letterSpacing: 0.8)),
        pw.SizedBox(height: 3),
        pw.Text(value, style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold)),
        if (sub != null && sub.isNotEmpty) ...[
          pw.SizedBox(height: 2),
          pw.Text(sub, style: pw.TextStyle(fontSize: 9, color: _muted)),
        ],
      ]),
    );
  }

  static pw.Widget _totalRow(String label, String value, {bool bold = false, PdfColor? color}) {
    return pw.Padding(
      padding: const pw.EdgeInsets.symmetric(vertical: 2),
      child: pw.Row(mainAxisAlignment: pw.MainAxisAlignment.spaceBetween, children: [
        pw.Text(label,
            style: pw.TextStyle(fontSize: bold ? 12 : 10, color: color ?? _muted,
                fontWeight: bold ? pw.FontWeight.bold : pw.FontWeight.normal)),
        pw.Text(value,
            style: pw.TextStyle(fontSize: bold ? 14 : 11, color: color,
                fontWeight: bold ? pw.FontWeight.bold : pw.FontWeight.normal)),
      ]),
    );
  }

  static pw.Widget _itemsTable(List<VoucherLine> lines, bool hasMoney, {bool challanOrder = false}) {
    // Calibrated for A4 (≈547pt usable): numbers get fixed, snug columns and
    // the product name takes everything left, so a usual name fits on ONE
    // line. SKU sits on the same line in small grey text. Discount columns are
    // dropped when no line has a discount.
    final hasDisc = hasMoney && lines.any((l) => (l.discountPct ?? 0) != 0);
    final hasGst = hasMoney && lines.any((l) => (l.gstPct ?? 0) > 0);
    final hasPackSize = lines.any((l) => l.showPackSize);
    final hasPackQty = lines.any((l) => l.showPackQty);
    final hasPackUnit = lines.any((l) => l.showPackUnit);
    // (header, width or null for flex, right-aligned)
    // Delivery Order: UOM goes last, after the quantity (Product | Pack Qty | Pack Unit |
    // Pack Size | Qty | UOM). Other vouchers keep UOM right after the product.
    final uomLast = challanOrder;
    final cols = <(String, double?, bool)>[
      ('#', 20.0, false),
      ('Product', null, false),
      if (!uomLast) ('UOM', 34.0, false),
      if (hasPackQty) ('Pack Qty', 46.0, true),
      if (hasPackUnit) ('Pack Unit', 54.0, false),
      if (hasPackSize) ('Pack Size', 46.0, true),
      ((hasPackSize || hasPackQty || hasPackUnit) ? 'Unit Qty' : 'Qty', 42.0, true),
      if (uomLast) ('UOM', 34.0, false),
      if (hasMoney) ('Rate', 56.0, true),
      if (hasDisc) ('Disc %', 38.0, true),
      if (hasDisc) ('Net Rate', 56.0, true),
      if (hasGst) ('GST %', 38.0, true),
      if (hasGst) ('GST', 52.0, true),
      if (hasMoney) ('Amount', 66.0, true),
    ];
    const cellPad = pw.EdgeInsets.symmetric(horizontal: 4, vertical: 4.5);
    const txt = pw.TextStyle(fontSize: 9.5);

    pw.Widget cell(String t, bool right, {bool head = false}) => pw.Container(
          alignment: right ? pw.Alignment.centerRight : pw.Alignment.centerLeft,
          padding: cellPad,
          child: pw.Text(t,
              style: head ? pw.TextStyle(fontSize: 8.5, fontWeight: pw.FontWeight.bold, color: _muted) : txt),
        );

    pw.Widget productCell(VoucherLine l) => pw.Container(
          alignment: pw.Alignment.centerLeft,
          padding: cellPad,
          child: pw.RichText(text: pw.TextSpan(children: [
            pw.TextSpan(text: l.product, style: txt),
            if (l.sku != null && l.sku!.trim().isNotEmpty)
              pw.TextSpan(text: '  ${l.sku}', style: pw.TextStyle(fontSize: 7.5, color: _muted)),
          ])),
        );

    return pw.Table(
      border: const pw.TableBorder(
        top: pw.BorderSide(color: _border, width: 1.0),
        bottom: pw.BorderSide(color: _border, width: 1.0),
        left: pw.BorderSide(color: _border, width: 1.0),
        right: pw.BorderSide(color: _border, width: 1.0),
        horizontalInside: pw.BorderSide(color: _border, width: 0.7),
        verticalInside: pw.BorderSide(color: _border, width: 0.7),
      ),
      columnWidths: {
        for (var i = 0; i < cols.length; i++)
          i: cols[i].$2 == null ? const pw.FlexColumnWidth(1) : pw.FixedColumnWidth(cols[i].$2!),
      },
      children: [
        pw.TableRow(
          decoration: const pw.BoxDecoration(color: _bg),
          verticalAlignment: pw.TableCellVerticalAlignment.middle,
          repeat: true,
          children: [for (final c in cols) cell(c.$1, c.$3, head: true)],
        ),
        for (var i = 0; i < lines.length; i++)
          () {
            final l = lines[i];
            final net = l.unitPrice != null ? l.unitPrice! * (1 - (l.discountPct ?? 0) / 100) : null;
            return pw.TableRow(
              verticalAlignment: pw.TableCellVerticalAlignment.middle,
              decoration: i.isOdd ? const pw.BoxDecoration(color: PdfColor.fromInt(0xFFFAFBFD)) : null,
              children: [
                cell('${i + 1}', false),
                productCell(l),
                if (!uomLast) cell(l.uom ?? '-', false),
                if (hasPackQty) cell(l.packQty != null ? _n4(l.packQty) : '-', true),
                if (hasPackUnit) cell((l.packUnit ?? '').isEmpty ? '-' : l.packUnit!, false),
                if (hasPackSize) cell(l.packSize != null ? _n4(l.packSize) : '-', true),
                cell(_n4(l.qty), true),
                if (uomLast) cell(l.uom ?? '-', false),
                if (hasMoney) cell(l.unitPrice != null ? _n4(l.unitPrice) : '-', true),
                if (hasDisc) cell((l.discountPct ?? 0) != 0 ? '${_n4(l.discountPct)}%' : '-', true),
                if (hasDisc) cell(net != null ? _n4(net) : '-', true),
                if (hasGst) cell((l.gstPct ?? 0) > 0 ? '${_n4(l.gstPct)}%' : '-', true),
                if (hasGst) cell((l.gstAmt ?? 0) > 0 ? _n4(l.gstAmt) : '-', true),
                if (hasMoney) cell(l.lineTotal != null ? _n4(l.lineTotal) : '-', true),
              ],
            );
          }(),
      ],
    );
  }
}

/// Customer aging at print time (the same five buckets as the Customer Aging report).
class VoucherAging {
  final double cur, b1, b2, b3, b4, balance;
  final String asOf;
  const VoucherAging({required this.cur, required this.b1, required this.b2, required this.b3, required this.b4, required this.balance, required this.asOf});
}

class VoucherLine {
  final String product;
  final String? sku;
  final String? uom;
  final double qty;
  final double? unitPrice;
  final double? discountPct;
  final double? lineTotal;
  final double? gstPct, gstAmt; // quotations only
  // Optional master-pack columns (Delivery Order, per-branch setting). A column shows when any
  // line asks for it; the value is blank when the product has no pack size.
  final bool showPackSize, showPackQty, showPackUnit;
  final double? packSize, packQty;
  final String? packUnit; // Ctn / Bundle ... (product pack name)

  VoucherLine({
    required this.product,
    this.sku,
    this.uom,
    required this.qty,
    this.unitPrice,
    this.discountPct,
    this.lineTotal,
    this.gstPct,
    this.gstAmt,
    this.showPackSize = false,
    this.showPackQty = false,
    this.showPackUnit = false,
    this.packUnit,
    this.packSize,
    this.packQty,
  });
}
