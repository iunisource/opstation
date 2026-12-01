// ignore_for_file: avoid_web_libraries_in_flutter
import 'dart:html' as html;

import 'package:intl/intl.dart';

import 'cash_voucher_print.dart' show amountInWordsPkr;

String _e(String? v) => (v ?? '').replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');

class SlipAttachment {
  final String url;
  final String name;
  final bool isPdf;
  const SlipAttachment(this.url, this.name, this.isPdf);
}

/// One payment line printed on its own, with its attachments under it.
/// (The whole-voucher print never shows attachments.)
void openPaymentSlipPrint({
  required String voucherNo,
  required DateTime date,
  required String paidFrom,
  required String paidTo,
  required String description,
  required double amount,
  required int lineNo,
  required String status,
  String orgName = '',
  String branchName = '',
  List<SlipAttachment> attachments = const [],
}) {
  final money = NumberFormat('#,##0.00');
  final att = attachments.isEmpty
      ? ''
      : '<div class="k" style="margin-top:14px">Attachments</div>${attachments.map((a) => a.isPdf ? '<div class="pdf">PDF: <a href="${_e(a.url)}" target="_blank">${_e(a.name)}</a></div>' : '<div class="im"><img src="${_e(a.url)}" alt="${_e(a.name)}"></div>').join()}';
  final htmlStr = '''<!DOCTYPE html><html><head><meta charset="UTF-8"><title>Payment ${_e(voucherNo)} line $lineNo</title><style>
    body{font-family:-apple-system,Segoe UI,Arial,sans-serif;padding:16px;color:#2d3748;max-width:760px;margin:0 auto}
    .org{text-align:center;font-size:10px;font-weight:700;letter-spacing:1.5px;color:#4a5568;text-transform:uppercase}
    h2{text-align:center;color:#1a56db;margin:1px 0 8px;font-size:17px}
    table{width:100%;border-collapse:collapse;font-size:12px}
    td{padding:6px 8px;border-bottom:1px solid #e2e8f0;vertical-align:top}
    td.l{width:130px;color:#718096;font-weight:600}
    .amt{font-size:16px;font-weight:800;color:#1a56db}
    .words{margin-top:8px;font-size:11px}
    .k{font-size:10px;font-weight:700;letter-spacing:1px;text-transform:uppercase;color:#718096;margin-bottom:4px}
    .im{margin:6px 0;page-break-inside:avoid}.im img{max-width:100%;max-height:520px;border:1px solid #e2e8f0}
    .pdf{margin:6px 0;font-size:12px}
    .sig{display:flex;gap:30px;margin-top:34px;font-size:10px;color:#718096}
    .sig div{flex:1;border-top:1px solid #718096;padding-top:4px}
    @media print{.no-print{display:none}body{padding:8mm 12mm}}
  </style></head><body>
  <div class="no-print" style="margin-bottom:14px"><button onclick="window.print()">Print</button></div>
  ${orgName.isEmpty ? '' : '<div class="org">${_e(orgName)}</div>'}
  <h2>Payment Slip</h2>
  <table>
    <tr><td class="l">Voucher #</td><td>${_e(voucherNo)} &nbsp;·&nbsp; line $lineNo &nbsp;·&nbsp; ${_e(status.toUpperCase())}</td></tr>
    <tr><td class="l">Date</td><td>${DateFormat('dd MMM yyyy').format(date)}${branchName.isEmpty ? '' : ' &nbsp;·&nbsp; ${_e(branchName)}'}</td></tr>
    <tr><td class="l">Paid from</td><td>${_e(paidFrom)}</td></tr>
    <tr><td class="l">Paid to</td><td>${_e(paidTo)}</td></tr>
    <tr><td class="l">Description</td><td>${_e(description.isEmpty ? '-' : description)}</td></tr>
    <tr><td class="l">Amount</td><td class="amt">Rs. ${money.format(amount)}</td></tr>
  </table>
  <div class="words"><b>In words:</b> ${_e(amountInWordsPkr(amount))}</div>
  $att
  <div class="sig"><div>Paid by</div><div>Received by</div></div>
  </body></html>''';
  final blob = html.Blob([htmlStr], 'text/html;charset=utf-8');
  html.window.open(html.Url.createObjectUrlFromBlob(blob), '_blank');
}
