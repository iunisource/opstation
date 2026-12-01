// ignore_for_file: avoid_web_libraries_in_flutter
import 'dart:html' as html;

import 'package:intl/intl.dart';

import 'cash_voucher_print.dart' show amountInWordsPkr;

String _esc(String? v) => (v ?? '').replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');

/// The text of one customer receipt — used for the WhatsApp message.
String paymentReceiptText({
  required String orgName,
  required String receiptNo,
  required DateTime date,
  required String customer,
  required double amount,
  String reference = '',
  String receivedIn = '',
  String bankDetails = '',
  String receivedBy = '',
}) {
  final money = NumberFormat('#,##0.00');
  return [
    if (orgName.isNotEmpty) orgName,
    'PAYMENT RECEIPT $receiptNo',
    'Date: ${DateFormat('dd MMM yyyy').format(date)}',
    'Received from: $customer',
    'Amount: Rs. ${money.format(amount)}',
    if (reference.isNotEmpty) 'Ref: $reference',
    if (receivedIn.isNotEmpty) 'Received in: $receivedIn',
    if (bankDetails.isNotEmpty) 'Paid by: $bankDetails',
    if (receivedBy.isNotEmpty) 'Received by: $receivedBy',
    'Thank you.',
  ].join('\n');
}

/// Opens WhatsApp (app or web) with [text] ready to send. When the customer's
/// phone is known the chat opens directly; a Pakistani number written as
/// 03xx… is turned into 923xx….
void shareOnWhatsApp(String text, {String? phone}) {
  var p = (phone ?? '').replaceAll(RegExp(r'[^0-9]'), '');
  if (p.startsWith('00')) p = p.substring(2);
  if (p.startsWith('0')) p = '92${p.substring(1)}';
  final base = p.length >= 10 ? 'https://wa.me/$p' : 'https://wa.me/';
  html.window.open('$base?text=${Uri.encodeComponent(text)}', '_blank');
}

/// A single customer's receipt (one CRV line), opened for print / save as PDF.
void openPaymentReceiptPrint({
  required String orgName,
  String branchName = '',
  required String receiptNo,
  required DateTime date,
  required String customer,
  required double amount,
  String reference = '', // paper CR ref / description of the line
  String receivedIn = '',
  String voucherNo = '',
  String collectedBy = '',
  String bankDetails = '', // e.g. "Cheque · 123456"
  String proofUrl = '', // signed link of the attachment
  bool proofIsPdf = false,
  String receivedBy = '', // the user who took the payment, printed under the signature line
}) {
  final money = NumberFormat('#,##0.00');
  row(String k, String v) => v.trim().isEmpty ? '' : '<div class="l"><span class="k">${_esc(k)}</span><b>${_esc(v)}</b></div>';
  final htmlStr = '''<!DOCTYPE html><html><head><meta charset="UTF-8"><title>Receipt ${_esc(receiptNo)}</title><style>@page{margin:0}
  body{font-family:-apple-system,Segoe UI,Arial,sans-serif;color:#2d3748;padding:24px;max-width:520px;margin:0 auto}
  .top{display:flex;justify-content:space-between;align-items:flex-start;border-bottom:2px solid #1a56db;padding-bottom:10px}
  .org{font-size:17px;font-weight:800;letter-spacing:.4px;color:#1a202c;text-transform:uppercase}
  .sub{font-size:11px;color:#718096}.title{font-size:11px;color:#718096;text-align:right}
  .no{font-size:15px;font-weight:800;color:#1a56db}
  .l{display:flex;justify-content:space-between;gap:16px;padding:7px 0;border-bottom:1px dashed #e2e8f0;font-size:13px}
  .k{color:#718096}
  .amt{background:#f0fdf4;border:1px solid #bbf7d0;border-radius:8px;padding:12px 14px;margin:14px 0;display:flex;justify-content:space-between;align-items:center;-webkit-print-color-adjust:exact;print-color-adjust:exact}
  .amt b{font-size:22px;color:#15803d}
  .words{font-size:11.5px;margin-bottom:10px}.words b{color:#1a56db}
  .att{margin:10px 0;font-size:11.5px}.att img{display:block;margin-top:6px;max-width:100%;max-height:300px;border:1px solid #e2e8f0;border-radius:4px}
  .foot{margin-top:16px;font-size:10px;color:#a0aec0}
  .sig{margin-top:34px;display:flex;justify-content:flex-end}.sig div{border-top:1px solid #718096;width:170px;text-align:center;font-size:10px;color:#718096;padding-top:3px}
  @media print{.no-print{display:none}body{padding:10mm 14mm}}
  </style></head><body>
  <div class="no-print" style="margin-bottom:14px"><button onclick="window.print()">Print / Save as PDF</button></div>
  <div class="top"><div><div class="org">${_esc(orgName)}</div>${branchName.isEmpty ? '' : '<div class="sub">${_esc(branchName)}</div>'}</div>
    <div><div class="title">PAYMENT RECEIPT</div><div class="no">${_esc(receiptNo)}</div></div></div>
  ${row('Date', DateFormat('dd MMM yyyy').format(date))}
  ${row('Received from', customer)}
  ${row('Reference', reference)}
  ${row('Received in', receivedIn)}
  ${row('Paid by', bankDetails)}
  <div class="amt"><span class="k">AMOUNT RECEIVED</span><b>Rs. ${money.format(amount)}</b></div>
  <div class="words"><b>Amount in words:</b> ${_esc(amountInWordsPkr(amount))}</div>
  ${proofUrl.isEmpty ? '' : (proofIsPdf ? '<div class="att"><span class="k">Attachment</span> <a href="${_esc(proofUrl)}" target="_blank">Open attached PDF</a></div>' : '<div class="att"><div class="k">Attachment</div><img src="${_esc(proofUrl)}" alt="Attachment"></div>')}
  <div class="sig"><div>Received by${receivedBy.isEmpty ? '' : '<br><b style="color:#2d3748;font-size:11.5px">${_esc(receivedBy)}</b>'}</div></div>
  <div class="foot">Computer-generated receipt${voucherNo.isEmpty ? '' : ' · issued from voucher ${_esc(voucherNo)}'}.</div>
  </body></html>''';
  final blob = html.Blob([htmlStr], 'text/html;charset=utf-8');
  html.window.open(html.Url.createObjectUrlFromBlob(blob), '_blank');
}
