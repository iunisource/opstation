import 'package:intl/intl.dart';

import 'cash_voucher_print.dart' show amountInWordsPkr;
import 'secure_print.dart';

class SlipAttachment {
  final String url;
  final String name;
  final bool isPdf;
  const SlipAttachment(this.url, this.name, this.isPdf);
}

/// One payment line printed on its own, with its attachments under it, registered with the system
/// so the QR code on the paper can be checked. (The whole-voucher print never shows attachments.)
Future<void> openPaymentSlipPrint({
  required String orgId,
  required String voucherId,
  required String lineKey,
  required String voucherNo,
  required DateTime date,
  required String paidFrom,
  required String paidTo,
  required String description,
  required double amount,
  required int lineNo,
  required String status,
  required String printedBy,
  String orgName = '',
  String branchName = '',
  String postedBy = '',
  String postedAt = '',
  List<SlipAttachment> attachments = const [],
}) {
  final posted = status == 'posted';
  final docNo = '$voucherNo / $lineNo';
  final imgs = [for (final a in attachments) a.url];
  return printSecure(
    beforeBuild: () async { for (var i = 0; i < attachments.length; i++) { if (!attachments[i].isPdf) imgs[i] = await embedImage(attachments[i].url); } },
    orgId: orgId, docType: 'cpv_line', docKey: '$voucherId/$lineKey', docNo: docNo, liveId: voucherId, printedBy: printedBy,
    snapshot: {
      'org': orgName, 'doc': docNo, 'date': DateFormat('dd MMM yyyy').format(date), 'party': paidTo,
      'amount': double.parse(amount.toStringAsFixed(2)), 'account': paidFrom, 'description': description, 'status': status,
    },
    buildHtml: (stamp) => securePage(
      title: 'Payment $docNo', docTitle: 'PAYMENT SLIP', orgName: orgName, branchName: branchName, docNo: docNo, date: date,
      bodyRowsHtml: secureRow('Paid from', paidFrom) + secureRow('Paid to', paidTo, bold: true) + secureRow('Description', description) +
          secureRow('Posted by', postedBy.isEmpty ? '' : '$postedBy${postedAt.isEmpty ? '' : ' · $postedAt'}'),
      amountValue: amount, amountWords: amountInWordsPkr(amount),
      attachmentsHtml: attachments.isEmpty ? '' : '<div class="att"><b>Attachments (${attachments.length})</b>${attachments.map((a) => a.isPdf ? '<div>PDF: <a href="${esc(a.url)}" target="_blank">${esc(a.name)}</a></div>' : '<img src="${esc(imgs[attachments.indexOf(a)])}" alt="${esc(a.name)}">').join()}</div>',
      signatureHtml: '<div class="sig"><div>Paid by</div></div>',
      stampText: posted ? 'POSTED' : 'DRAFT', stampGood: posted, stamp: stamp,
    ),
  );
}
