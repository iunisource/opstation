// ignore_for_file: avoid_web_libraries_in_flutter
import 'dart:html' as html;

import 'package:intl/intl.dart';

import 'cash_voucher_print.dart' show amountInWordsPkr;
import 'secure_print.dart';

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

/// A single customer's receipt (one CRV line), registered with the system so the QR code on the
/// paper can be checked, then opened for print / save as PDF.
Future<void> openPaymentReceiptPrint({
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
  String orgId = '',
  String voucherId = '',
  String lineKey = '',
  String status = 'posted',
  String printedBy = '',
}) {
  final posted = status == 'posted';
  var proof = proofUrl;
  return printSecure(
    beforeBuild: () async { if (!proofIsPdf) proof = await embedImage(proofUrl); },
    orgId: orgId, docType: 'crv_receipt', docKey: '$voucherId/$lineKey', docNo: receiptNo, liveId: voucherId, printedBy: printedBy,
    snapshot: {
      'org': orgName, 'doc': receiptNo, 'date': DateFormat('dd MMM yyyy').format(date), 'party': customer,
      'amount': double.parse(amount.toStringAsFixed(2)), 'account': receivedIn, 'reference': reference, 'paid_by': bankDetails, 'status': status,
    },
    buildHtml: (stamp) => securePage(
      title: 'Receipt $receiptNo', docTitle: 'PAYMENT RECEIPT', orgName: orgName, branchName: branchName, docNo: receiptNo, date: date,
      bodyRowsHtml: secureRow('Received from', customer, bold: true) + secureRow('Reference', reference) + secureRow('Received in', receivedIn) +
          secureRow('Paid by', bankDetails) + secureRow('Voucher', voucherNo),
      amountValue: amount, amountWords: amountInWordsPkr(amount),
      attachmentsHtml: proofUrl.isEmpty ? '' : (proofIsPdf
          ? '<div class="att"><b>Attachment</b> <a href="${esc(proofUrl)}" target="_blank">Open attached PDF</a></div>'
          : '<div class="att"><b>Attachment</b><img src="${esc(proof)}" alt="Attachment could not be loaded"></div>'),
      signatureHtml: '<div class="sig"><div>Received by${receivedBy.isEmpty ? '' : '<br><b style="color:#2d3748;font-size:12px">${esc(receivedBy)}</b>'}</div></div>',
      stampText: posted ? 'RECEIVED' : 'DRAFT', stampGood: posted, stamp: stamp,
    ),
  );
}
