// ignore_for_file: avoid_web_libraries_in_flutter
import 'dart:html' as html;

import 'package:barcode/barcode.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

String esc(String? v) => (v ?? '').replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');

/// What the server returned when this print was registered.
class PrintStamp {
  final bool registered;
  final String code;
  final int copyNo;
  final String verifyUrl;
  final String printedAt;
  final String printedBy;
  final String error; // why registration failed (shown small on the paper)
  const PrintStamp({required this.registered, this.code = '', this.copyNo = 1, this.verifyUrl = '', this.printedAt = '', this.printedBy = '', this.error = ''});
}

/// Opens the print window straight away (so the browser allows it), registers the print with the
/// server, then fills the window with the finished page. If the registration fails the page is
/// still printed, but clearly marked as not registered so nobody mistakes it for a checked one.
Future<void> printSecure({
  required String orgId,
  required String docType, // 'cpv_line' | 'crv_receipt'
  required String docKey,
  required String docNo,
  required String liveId,
  required Map<String, dynamic> snapshot,
  required String printedBy,
  required String Function(PrintStamp stamp) buildHtml,
  Future<void> Function()? beforeBuild, // e.g. embed attachment photos so they print reliably
}) async {
  final win = html.window.open('about:blank', '_blank');
  var stamp = const PrintStamp(registered: false);
  try {
    if (orgId.isNotEmpty) {
      final r = await Supabase.instance.client.rpc('register_print', params: {
        'p_org': orgId, 'p_doc_type': docType, 'p_doc_key': docKey, 'p_doc_no': docNo, 'p_live_id': liveId, 'p_snapshot': snapshot,
      });
      final m = Map<String, dynamic>.from(r as Map);
      final code = '${m['code']}';
      stamp = PrintStamp(
        registered: true, code: code, copyNo: (m['copy_no'] as num?)?.toInt() ?? 1,
        verifyUrl: '${html.window.location.origin}/verify.html?c=$code',
        printedAt: DateFormat('dd MMM yyyy, HH:mm').format(DateTime.now()), printedBy: printedBy,
      );
    }
  } catch (e) {
    final m = '$e'.replaceAll(RegExp(r'\s+'), ' ');
    stamp = PrintStamp(registered: false, error: m.length > 140 ? m.substring(0, 140) : m);
  }
  try { if (beforeBuild != null) await beforeBuild(); } catch (_) {}
  final blob = html.Blob([buildHtml(stamp)], 'text/html;charset=utf-8');
  final url = html.Url.createObjectUrlFromBlob(blob);
  try {
    // ignore: unnecessary_null_comparison
    if (win != null) { win.location.href = url; return; }
  } catch (_) {}
  html.window.open(url, '_blank');
}

/// Downloads an image and returns it as a data: URI so it prints without depending on the network
/// or an expiring link. Falls back to the original link if the download fails.
Future<String> embedImage(String url) async {
  if (url.isEmpty || url.startsWith('data:')) return url;
  try {
    final req = await html.HttpRequest.request(url, responseType: 'blob');
    final blob = req.response as html.Blob;
    final rd = html.FileReader()..readAsDataUrl(blob);
    await rd.onLoadEnd.first;
    final r = rd.result;
    return r is String && r.startsWith('data:') ? r : url;
  } catch (_) {
    return url;
  }
}

String _qrSvg(String data, double size) => Barcode.qrCode(errorCorrectLevel: BarcodeQRCorrectionLevel.medium).toSvg(data, width: size, height: size, drawText: false);

/// The shared look of a secure document: security border and pattern, organisation watermark,
/// status stamp, boxed amount, QR + code footer and a micro-text line.
String securePage({
  required String title,
  required String docTitle,
  required String orgName,
  String branchName = '',
  required String docNo,
  required DateTime date,
  required String bodyRowsHtml,
  required double amountValue,
  required String amountWords,
  String attachmentsHtml = '',
  String signatureHtml = '',
  String stampText = 'POSTED',
  bool stampGood = true,
  required PrintStamp stamp,
}) {
  final money = NumberFormat('#,##0.00');
  final dup = stamp.registered && stamp.copyNo > 1;
  final wm = esc(orgName.isEmpty ? 'ORIGINAL' : orgName.toUpperCase());
  final micro = esc(List.filled(14, '$docNo ${money.format(amountValue)} ${stamp.code}').join('  ·  '));
  final stColor = stampGood ? '#2f855a' : '#b7791f';
  final footer = stamp.registered
      ? '''<div class="qr">${_qrSvg(stamp.verifyUrl, 78)}</div>
        <div>Scan to check that this document is genuine and unaltered.<br>
        Verification code: <b>${esc(stamp.code)}</b><br>
        Printed by ${esc(stamp.printedBy)} · ${esc(stamp.printedAt)} · <b>${dup ? 'DUPLICATE – copy ${stamp.copyNo}' : 'Original'}</b><br>
        Valid only if the details above match the page the QR code opens.</div>'''
      : '''<div><b style="color:#b91c1c">NOT REGISTERED.</b> This copy could not be recorded in the system (no connection or no access),
        so it cannot be verified. Print it again when you are online.${stamp.error.isEmpty ? '' : '<br><span style="font-size:8px;color:#94a3b8">${esc(stamp.error)}</span>'}</div>''';
  return '''<!DOCTYPE html><html><head><meta charset="UTF-8"><title>${esc(title)}</title><style>
  @page{size:A4;margin:0}
  *{-webkit-print-color-adjust:exact;print-color-adjust:exact}
  body{margin:0;font-family:-apple-system,Segoe UI,Arial,sans-serif;color:#1a202c;background:#eef2f7}
  .page{position:relative;width:186mm;min-height:268mm;margin:8mm auto;background:#fff;padding:14mm 14mm 40mm;box-sizing:border-box;overflow:hidden}
  .pat{position:absolute;inset:0;background:repeating-linear-gradient(135deg,rgba(26,86,219,.04) 0 2px,transparent 2px 9px)}
  .wm{position:absolute;inset:-25% 0 25% 0;display:flex;align-items:center;justify-content:center;transform:rotate(-28deg);font-size:58px;font-weight:900;color:rgba(26,86,219,.06);letter-spacing:5px;white-space:nowrap}
  .dupwm{position:absolute;inset:20% 0 -20% 0;display:flex;align-items:center;justify-content:center;transform:rotate(-28deg);font-size:84px;font-weight:900;color:rgba(185,28,28,.12);letter-spacing:6px}
  .b1{position:absolute;inset:4mm;border:2px solid #1a56db;border-radius:4px}.b2{position:absolute;inset:5.2mm;border:1px solid #93b4f5;border-radius:2px}
  .hd{position:relative;display:flex;justify-content:space-between;align-items:flex-start}
  .org{font-size:12px;font-weight:800;letter-spacing:2px;color:#334155;text-transform:uppercase}
  h2{margin:3px 0 0;color:#1a56db;font-size:22px;letter-spacing:.6px}.br{font-size:11px;color:#64748b;margin-top:2px}
  .no{text-align:right;font-size:11px;color:#64748b}.no b{display:block;font-size:17px;color:#0f172a;letter-spacing:1px;font-family:ui-monospace,Menlo,monospace}
  .stamp{position:absolute;right:16mm;top:34mm;border:3px solid $stColor;color:$stColor;font-weight:900;font-size:22px;letter-spacing:3px;padding:2px 12px;transform:rotate(-9deg);border-radius:4px;opacity:.85}
  table{position:relative;width:100%;border-collapse:collapse;font-size:13px;margin-top:18mm}
  td{padding:8px 8px;border-bottom:1px solid #e2e8f0;vertical-align:top}td.l{width:130px;color:#64748b;font-weight:600}
  .amtbox{position:relative;margin-top:16px;display:flex;gap:12px;align-items:stretch}
  .amt{border:2px solid #1a56db;border-radius:6px;padding:9px 16px;background:#f0f5ff}.amt small,.words small{display:block;font-size:9px;letter-spacing:1.5px;color:#475569;font-weight:700}
  .amt b{font-size:24px;color:#1a56db}
  .words{flex:1;border:1px dashed #94a3b8;border-radius:6px;padding:9px 13px;font-size:13px;display:flex;flex-direction:column;justify-content:center}
  .att{position:relative;margin-top:14px;font-size:11.5px;color:#475569}.att img{display:block;margin:6px 0;max-width:100%;max-height:420px;border:1px solid #e2e8f0}
  .sig{position:relative;display:flex;justify-content:flex-end;margin-top:38px}.sig div{border-top:1px solid #64748b;width:190px;text-align:center;font-size:10.5px;color:#64748b;padding-top:4px}
  .ver{position:absolute;left:9mm;right:9mm;bottom:9mm;display:flex;gap:14px;align-items:center;border-top:1px solid #cbd5e1;padding-top:10px;font-size:10px;color:#475569;line-height:1.55}
  .ver b{color:#0f172a;font-family:ui-monospace,Menlo,monospace;letter-spacing:.8px}
  .qr svg{width:78px;height:78px;display:block}
  .micro{position:absolute;left:9mm;right:9mm;bottom:5.6mm;font-size:4.4px;letter-spacing:.4px;color:#64748b;white-space:nowrap;overflow:hidden}
  @media print{body{background:#fff}.page{margin:0;width:210mm;min-height:297mm;box-shadow:none}.no-print{display:none}}
  </style></head><body>
  <div class="no-print" style="text-align:center;padding:12px"><button onclick="window.print()" style="font-size:14px;padding:8px 18px">Print / Save as PDF</button></div>
  <div class="page"><div class="pat"></div><div class="wm">$wm</div>${dup ? '<div class="dupwm">DUPLICATE</div>' : ''}<div class="b1"></div><div class="b2"></div>
    <div class="hd"><div><div class="org">${esc(orgName)}</div><h2>${esc(docTitle)}</h2>${branchName.isEmpty ? '' : '<div class="br">${esc(branchName)}</div>'}</div>
      <div class="no">Document No.<b>${esc(docNo)}</b>${DateFormat('dd MMM yyyy').format(date)}</div></div>
    <div class="stamp">${esc(stampText)}</div>
    <table>$bodyRowsHtml</table>
    <div class="amtbox"><div class="amt"><small>AMOUNT (PKR)</small><b>${money.format(amountValue)}</b></div><div class="words"><small>AMOUNT IN WORDS</small>*** ${esc(amountWords)} ***</div></div>
    $attachmentsHtml
    $signatureHtml
    <div class="ver">$footer</div><div class="micro">$micro</div>
  </div></body></html>''';
}

String secureRow(String k, String v, {bool bold = false}) => v.trim().isEmpty ? '' : '<tr><td class="l">${esc(k)}</td><td>${bold ? '<b>${esc(v)}</b>' : esc(v)}</td></tr>';
