import 'dart:html' as html;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:opstation_web/core/utils/unique_id.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/storage/image_compress.dart';
import '../../../core/layout/narrow_layout.dart';
import '../../../core/utils/friendly_error.dart';
import 'collection_approval.dart';
import 'pending_collections_sheet.dart' show collectionLineDescription;
import '../services/voucher_prefix.dart';

class _CrvOutcome {
  final String voucherNumber;
  final Object? error;
  _CrvOutcome(this.voucherNumber, this.error);
}

class RecordedCollection {
  final String id, customerId, customerLabel, receiptNo, manualRef, mode;
  final double amount;
  final String? voucherNumber; // set when a CRV was posted with this payment
  final String? warning; // set when the payment was saved but the CRV could not be posted
  final bool sentForApproval; // approval is on: the payment waits for an approver before it can be posted
  RecordedCollection({
    required this.id, required this.customerId, required this.customerLabel, required this.receiptNo,
    required this.manualRef, required this.mode, required this.amount, this.voucherNumber, this.warning, this.sentForApproval = false,
  });
}

/// "Record collection" — the office records a payment (e.g. an outstation
/// customer paying remotely). It lands in Pending collections, or — with the
/// switch on — is posted straight away as a CRV holding this payment only.
///   Go Paperless ON : a system receipt number is issued; the manual CR ref is optional.
///   Go Paperless OFF: no system number; the manual CR ref is required.
class RecordCollectionDialog extends StatefulWidget {
  final String orgId;
  final String? branchId;
  final String userId, userName;
  final bool paperless;
  final List<Map<String, dynamic>> customers; // {id, label, phone?}
  final List<Map<String, dynamic>> cashAccounts; // {id, label}
  final bool canPost; // may post a CRV here (Receipt Vouchers access); false hides the switch
  final Map<String, dynamic>? presetCustomer; // opened from a customer: that customer is fixed
  final double outstanding;
  final bool approvalOn; // collections need approval before posting
  final bool canSelfApprove; // the user is the only approver, so may approve their own entry
  const RecordCollectionDialog({
    super.key, required this.orgId, required this.branchId, required this.userId, required this.userName,
    required this.paperless, required this.customers, required this.cashAccounts,
    this.canPost = true, this.presetCustomer, this.outstanding = 0, this.approvalOn = false, this.canSelfApprove = false,
  });

  static Future<RecordedCollection?> show(BuildContext context, RecordCollectionDialog d) =>
      showDialog<RecordedCollection>(context: context, barrierDismissible: false, builder: (_) => d);

  @override
  State<RecordCollectionDialog> createState() => _RecordCollectionDialogState();
}

class _RecordCollectionDialogState extends State<RecordCollectionDialog> {
  Map<String, dynamic>? _cust;
  final _custCtrl = TextEditingController();
  final _amtCtrl = TextEditingController();
  final _manualCtrl = TextEditingController();
  final _bankRefCtrl = TextEditingController();
  final _notesCtrl = TextEditingController();
  String _mode = 'cash';
  bool _autoPost = false;
  String? _cashAccId;
  bool _busy = false;
  String? _err;
  String? _fileName;
  Uint8List? _fileBytes;
  String _fileType = '';

  @override
  void initState() {
    super.initState();
    if (widget.presetCustomer != null) {
      _cust = widget.presetCustomer;
      _custCtrl.text = '${widget.presetCustomer!['label']}';
    }
  }

  @override
  void dispose() {
    _custCtrl.dispose();
    _amtCtrl.dispose();
    _manualCtrl.dispose();
    _bankRefCtrl.dispose();
    _notesCtrl.dispose();
    super.dispose();
  }

  Widget _label(String t) => Padding(padding: const EdgeInsets.only(bottom: 3), child: Text(t, style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)));

  Widget _pill(String label, String v) {
    final on = _mode == v;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => setState(() => _mode = v),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          decoration: BoxDecoration(color: on ? AppTheme.primary : Colors.white, border: Border.all(color: on ? AppTheme.primary : const Color(0xFFCBD5E1)), borderRadius: BorderRadius.circular(14)),
          child: Text(label, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: on ? Colors.white : const Color(0xFF475569))),
        ),
      ),
    );
  }

  Future<String> _nextCrvNumber(SupabaseClient c) async {
    final yr = DateTime.now().year.toString();
    final ex = await c.from('crv_vouchers').select('voucher_number').eq('org_id', widget.orgId).like('voucher_number', '${await VoucherPrefix.of(widget.orgId)}CRV-$yr-%');
    int mx = 0;
    for (final r in (ex as List)) {
      final n = int.tryParse((r['voucher_number'] as String? ?? '').split('-').last) ?? 0;
      if (n > mx) mx = n;
    }
    return '${await VoucherPrefix.of(widget.orgId)}CRV-$yr-${(mx + 1).toString().padLeft(4, '0')}';
  }

  /// A CRV holding only this payment, posted through the same atomic post_crv as the CRV screen.
  Future<_CrvOutcome> _postCrv(SupabaseClient c, String collectionId, String receiptNo, String manual, double amount) async {
    final accName = '${widget.cashAccounts.firstWhere((a) => a['id'] == _cashAccId)['label']}';
    final vNum = await _nextCrvNumber(c);
    final vid = 'crv_${DateTime.now().millisecondsSinceEpoch}';
    final now = DateTime.now().toUtc().toIso8601String();
    await c.from('crv_vouchers').insert({
      'id': vid, 'org_id': widget.orgId, 'branch_id': widget.branchId ?? '', 'voucher_number': vNum,
      'voucher_date': DateFormat('yyyy-MM-dd').format(DateTime.now()),
      'cash_account_id': _cashAccId, 'cash_account_name': accName, 'status': 'posted', 'total_amount': amount,
      'created_by': widget.userId, 'posted_by': widget.userId, 'posted_at': now, 'posted_by_name': widget.userName,
    });
    try {
      await c.from('crv_voucher_lines').insert({
        'id': uniqueId('crvl'), 'voucher_id': vid, 'account_type': 'customer', 'account_id': _cust!['id'],
        'account_name': _cust!['label'],
        'description': collectionLineDescription(receiptNo: receiptNo, manualRef: manual, collectedBy: widget.userName, mode: _mode, bankRef: _bankRefCtrl.text.trim()),
        'amount': amount, 'line_order': 0, 'source_type': 'office', 'source_id': collectionId,
        if (receiptNo.isNotEmpty) 'receipt_no': receiptNo,
        if (manual.isNotEmpty) 'manual_ref': manual,
      });
      await c.rpc('post_crv', params: {'p_voucher_id': vid});
    } catch (e) {
      // Never leave a "posted" voucher that is not in the ledger: back to draft,
      // exactly as the CRV screen does. The payment stays on that draft voucher.
      try {
        await c.from('crv_vouchers').update({'status': 'draft', 'posted_by': null, 'posted_at': null, 'posted_by_name': null}).eq('id', vid);
      } catch (_) {}
      return _CrvOutcome(vNum, e);
    }
    try {
      for (final a in const ['created', 'posted']) {
        await c.from('crv_audit_trail').insert({
          'id': uniqueId('aud'), 'voucher_id': vid, 'action': a, 'performed_by': widget.userId,
          'performed_by_name': widget.userName, 'performed_at': now,
          'notes': 'Recorded as a single payment · Rs. ${amount.toStringAsFixed(2)} · $accName',
        });
      }
    } catch (_) {}
    return _CrvOutcome(vNum, null);
  }

  /// Optional proof (cheque / transfer slip / receipt photo). Photos are shrunk before
  /// upload (about 1600 px, JPEG), so a 5 MB phone photo becomes a few hundred KB.
  /// PDFs go up as they are, up to 5 MB.
  void _pickFile() {
    final input = html.FileUploadInputElement()..accept = 'image/*,application/pdf';
    input.onChange.listen((_) {
      final f = input.files?.isNotEmpty == true ? input.files!.first : null;
      if (f == null) return;
      final isImg = f.type.startsWith('image/');
      if (!isImg && f.size > 5 * 1024 * 1024) { setState(() => _err = 'That PDF is over 5 MB. Choose a smaller file.'); return; }
      if (isImg && f.size > 25 * 1024 * 1024) { setState(() => _err = 'That photo is over 25 MB. Choose a smaller one.'); return; }
      final rd = html.FileReader()..readAsArrayBuffer(f);
      rd.onLoadEnd.listen((_) async {
        final r = rd.result;
        if (r is! ByteBuffer && r is! Uint8List) return;
        var bytes = r is Uint8List ? r : (r as ByteBuffer).asUint8List();
        var name = f.name, type = f.type;
        if (isImg) {
          final (b, m, ext) = await compressImageBytes(bytes, mime: f.type);
          bytes = b; type = m;
          name = '${name.contains('.') ? name.substring(0, name.lastIndexOf('.')) : name}.$ext';
        }
        if (!mounted) return;
        setState(() { _fileBytes = bytes; _fileName = name; _fileType = type; _err = null; });
      });
    });
    input.click();
  }

  Future<String?> _uploadProof(SupabaseClient c, String collectionId) async {
    if (_fileBytes == null) return null;
    final safe = (_fileName ?? 'proof').replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final path = '${widget.orgId}/$collectionId/$safe';
    await c.storage.from('collection-proofs').uploadBinary(path, _fileBytes!, fileOptions: FileOptions(contentType: _fileType.isEmpty ? null : _fileType, upsert: true));
    return path;
  }

  Future<void> _save() async {
    final amount = double.tryParse(_amtCtrl.text.replaceAll(',', '').trim()) ?? 0;
    final manual = _manualCtrl.text.trim();
    if (_cust == null) return setState(() => _err = 'Choose the customer.');
    if (amount <= 0) return setState(() => _err = 'Enter the amount received.');
    if (!widget.paperless && manual.isEmpty) return setState(() => _err = 'Enter the manual CR ref (paper receipt number).');
    if (_mode != 'cash' && _bankRefCtrl.text.trim().isEmpty) return setState(() => _err = _mode == 'cheque' ? 'Enter the cheque number and bank.' : 'Enter the bank transfer reference.');
    if (_autoPost && (!widget.canPost || (widget.approvalOn && !widget.canSelfApprove))) _autoPost = false;
    if (_autoPost && !widget.canPost) return setState(() => _err = 'You do not have access to post a voucher.');
    if (_autoPost && _cashAccId == null) return setState(() => _err = 'Choose the account the money was received into.');
    setState(() { _busy = true; _err = null; });
    final c = Supabase.instance.client;
    try {
      var receiptNo = '';
      if (widget.paperless) {
        final r = await c.rpc('issue_receipt_no', params: {'p_org': widget.orgId, 'p_user': widget.userId});
        receiptNo = '${r ?? ''}';
        if (receiptNo.isEmpty && manual.isEmpty) {
          setState(() { _busy = false; _err = 'No receipt number could be issued. Check Go Paperless is on for this organisation, or enter the manual CR ref.'; });
          return;
        }
      }
      final id = 'oc_${DateTime.now().millisecondsSinceEpoch}';
      String? proofPath;
      try { proofPath = await _uploadProof(c, id); } catch (e) {
        setState(() { _busy = false; _err = friendlyError('The attachment could not be uploaded, nothing was saved', e); });
        return;
      }
      await c.from('office_collections').insert({
        'id': id, 'org_id': widget.orgId, 'branch_id': widget.branchId, 'customer_id': _cust!['id'],
        'customer_name': _cust!['label'], 'amount': amount, 'mode': _mode,
        if (receiptNo.isNotEmpty) 'receipt_no': receiptNo,
        if (manual.isNotEmpty) 'manual_ref': manual,
        if (_bankRefCtrl.text.trim().isNotEmpty) 'bank_ref': _bankRefCtrl.text.trim(),
        if (_autoPost) 'received_into_id': _cashAccId,
        if (proofPath != null) 'proof_path': proofPath,
        if (_notesCtrl.text.trim().isNotEmpty) 'notes': _notesCtrl.text.trim(),
        'created_by': widget.userId, 'created_by_name': widget.userName,
      });
      String? crvNo, warn;
      var approvedBySelf = false;
      if (_autoPost) {
        try {
          if (widget.approvalOn) {
            await decideCollections(widget.orgId, [{'source_type': 'office', 'source_id': id}], true);
            approvedBySelf = true;
          }
          final o = await _postCrv(c, id, receiptNo, manual, amount);
          if (o.error == null) {
            crvNo = o.voucherNumber;
          } else {
            warn = friendlyError('The payment is saved and added to draft ${o.voucherNumber}, but the CRV could not be posted', o.error!);
          }
        } catch (e) {
          warn = friendlyError('The payment is saved in Pending, but the CRV could not be created', e);
        }
      }
      if (!mounted) return;
      Navigator.of(context).pop(RecordedCollection(
        id: id, customerId: '${_cust!['id']}', customerLabel: '${_cust!['label']}', receiptNo: receiptNo,
        manualRef: manual, mode: _mode, amount: amount, voucherNumber: crvNo, warning: warn,
        sentForApproval: widget.approvalOn && !approvedBySelf,
      ));
    } catch (e) {
      if (mounted) setState(() { _busy = false; _err = friendlyError('That did not save', e); });
    }
  }

  @override
  Widget build(BuildContext context) {
    final bankLike = _mode != 'cash';
    final narrow = isNarrowWidth(context);
    return AlertDialog(
      insetPadding: narrow ? const EdgeInsets.symmetric(horizontal: 8, vertical: 12) : const EdgeInsets.symmetric(horizontal: 40, vertical: 24),
      contentPadding: narrow ? const EdgeInsets.fromLTRB(14, 8, 14, 0) : const EdgeInsets.fromLTRB(24, 20, 24, 24),
      actionsPadding: narrow ? const EdgeInsets.fromLTRB(10, 8, 10, 10) : null,
      title: const Text('Record collection', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
      content: SizedBox(
        width: narrow ? double.maxFinite : 600,
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(
              widget.paperless
                  ? 'Creates a pending collection with its own receipt number. It appears at once in Pending collections.'
                  : 'Go Paperless is off: no system receipt number is issued. Enter the paper CR number.',
              style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary),
            ),
            const SizedBox(height: 12),
            rowOrColumn(narrow, [
              Expanded(
                flex: 3,
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  _label('Customer *'),
                  if (widget.presetCustomer != null) ...[
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                      decoration: BoxDecoration(color: const Color(0xFFF1F5F9), border: Border.all(color: const Color(0xFFCBD5E1)), borderRadius: BorderRadius.circular(4)),
                      child: Text('${widget.presetCustomer!['label']}', style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
                    ),
                    if (widget.outstanding > 0)
                      Padding(padding: const EdgeInsets.only(top: 3), child: Text('Outstanding Rs. ${NumberFormat('#,##0.00').format(widget.outstanding)}', style: const TextStyle(fontSize: 11, color: Colors.red))),
                  ] else
                  Autocomplete<Map<String, dynamic>>(
                    displayStringForOption: (o) => '${o['label']}',
                    optionsBuilder: (v) {
                      final q = v.text.trim().toLowerCase();
                      final l = q.isEmpty ? widget.customers : widget.customers.where((c) => '${c['label']}'.toLowerCase().contains(q));
                      return l.take(40);
                    },
                    onSelected: (o) => setState(() => _cust = o),
                    fieldViewBuilder: (ctx, ctrl, focus, onSubmit) => TextField(
                      controller: ctrl,
                      focusNode: focus,
                      // Enter picks the highlighted customer (the first one until you use the arrow keys).
                      onSubmitted: (_) => onSubmit(),
                      decoration: InputDecoration(
                        hintText: 'Search customer…', isDense: true,
                        suffixIcon: _cust != null ? const Icon(Icons.check_circle, color: Colors.green, size: 16) : null,
                      ),
                      onChanged: (_) { if (_cust != null) setState(() => _cust = null); },
                    ),
                  ),
                ]),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 2,
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  _label('Amount (Rs.) *'),
                  TextField(
                    controller: _amtCtrl,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]'))],
                    decoration: const InputDecoration(isDense: true, hintText: '0.00'),
                  ),
                ]),
              ),
            ]),
            const SizedBox(height: 12),
            Wrap(runSpacing: 6, children: [_pill('Cash', 'cash'), _pill('Cheque', 'cheque'), _pill('Bank transfer', 'bank')]),
            const SizedBox(height: 12),
            rowOrColumn(narrow, [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  _label('Receipt No.'),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                    decoration: BoxDecoration(color: const Color(0xFFEFF6FF), border: Border.all(color: const Color(0xFF93C5FD)), borderRadius: BorderRadius.circular(4)),
                    child: Text(widget.paperless ? '🔒 issued on save' : '— not issued (paperless off)',
                        style: TextStyle(fontSize: 12.5, color: widget.paperless ? const Color(0xFF1D4ED8) : AppTheme.textSecondary, fontWeight: FontWeight.w600)),
                  ),
                ]),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  _label(widget.paperless ? 'Manual CR ref (paper slip, optional)' : 'Manual CR ref (paper receipt no.) *'),
                  TextField(controller: _manualCtrl, decoration: const InputDecoration(isDense: true, hintText: 'e.g. B1250')),
                ]),
              ),
            ]),
            if (bankLike) ...[
              const SizedBox(height: 12),
              _label(_mode == 'cheque' ? 'Cheque no. / bank *' : 'Bank reference (transaction / IBAN ref) *'),
              TextField(controller: _bankRefCtrl, decoration: const InputDecoration(isDense: true)),
            ],
            const SizedBox(height: 12),
            _label('Attachment (optional) — slip, cheque or receipt photo'),
            Row(children: [
              OutlinedButton.icon(
                onPressed: _busy ? null : _pickFile,
                icon: const Icon(Icons.attach_file, size: 16),
                label: Text(_fileName == null ? 'Attach file' : 'Change file'),
              ),
              const SizedBox(width: 10),
              if (_fileName != null) ...[
                Flexible(child: Text('${_fileName!}  ·  ${(_fileBytes!.length / 1024).round()} KB', overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12))),
                IconButton(
                  tooltip: 'Remove', iconSize: 16, visualDensity: VisualDensity.compact,
                  onPressed: _busy ? null : () => setState(() { _fileName = null; _fileBytes = null; _fileType = ''; }),
                  icon: const Icon(Icons.close),
                ),
              ] else
                const Flexible(child: Text('Photo (auto-compressed) or PDF up to 5 MB', style: TextStyle(fontSize: 11.5, color: AppTheme.textSecondary))),
            ]),
            const SizedBox(height: 12),
            _label('Notes (optional)'),
            TextField(controller: _notesCtrl, decoration: const InputDecoration(isDense: true)),
            const SizedBox(height: 12),
            if (!widget.canPost || (widget.approvalOn && !widget.canSelfApprove))
              Text(
                widget.approvalOn
                    ? 'Approval is required: this payment waits in Pending collections until an approver approves it, then it can be posted on a Receipt Voucher.'
                    : 'This payment goes to Pending collections. An accountant posts it on a Receipt Voucher.',
                style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary),
              )
            else
            Container(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
              decoration: BoxDecoration(color: const Color(0xFFF8FAFC), border: Border.all(color: const Color(0xFFE2E8F0)), borderRadius: BorderRadius.circular(8)),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Switch(value: _autoPost, onChanged: (v) => setState(() => _autoPost = v)),
                  const SizedBox(width: 6),
                  const Expanded(child: Text('Post a CRV with this payment only', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700))),
                ]),
                if (!_autoPost)
                  const Text('Off: the payment waits in Pending collections and is posted later with the other receipts.', style: TextStyle(fontSize: 11.5, color: AppTheme.textSecondary))
                else ...[
                  _label('Received into *'),
                  DropdownButtonFormField<String>(
                    value: _cashAccId,
                    isExpanded: true,
                    decoration: const InputDecoration(isDense: true),
                    hint: const Text('Select cash / bank account'),
                    items: [for (final a in widget.cashAccounts) DropdownMenuItem<String>(value: '${a['id']}', child: Text('${a['label']}', overflow: TextOverflow.ellipsis))],
                    onChanged: (v) => setState(() => _cashAccId = v),
                  ),
                ],
              ]),
            ),
            if (_err != null) Padding(padding: const EdgeInsets.only(top: 10), child: Text(_err!, style: const TextStyle(color: Colors.red, fontSize: 12.5))),
          ]),
        ),
      ),
      actions: [
        TextButton(onPressed: _busy ? null : () => Navigator.of(context).pop(), child: const Text('Cancel')),
        ElevatedButton(
          style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary),
          onPressed: _busy ? null : _save,
          child: _busy
              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
              : Text(_autoPost ? 'Save & post CRV' : 'Save'),
        ),
      ],
    );
  }
}


/// Shown after Save while approval is on: the payment is recorded but cannot be posted yet.
Future<void> showSentForApproval(BuildContext context, RecordedCollection r) {
  final no = r.receiptNo.isNotEmpty ? r.receiptNo : r.manualRef;
  return showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Row(children: const [
        Icon(Icons.check_circle, color: Color(0xFF15803D), size: 26),
        SizedBox(width: 10),
        Expanded(child: Text('Saved and sent for approval', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800))),
      ]),
      content: SizedBox(
        width: isNarrowWidth(ctx) ? double.maxFinite : 420,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: const Color(0xFFF0FDF4), border: Border.all(color: const Color(0xFFBBF7D0)), borderRadius: BorderRadius.circular(8)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (no.isNotEmpty) Text(no, style: const TextStyle(fontWeight: FontWeight.w800, color: AppTheme.primary)),
              Text(r.customerLabel, style: const TextStyle(fontSize: 13)),
              Text('Rs. ${NumberFormat('#,##0.00').format(r.amount)}', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
            ]),
          ),
          const SizedBox(height: 12),
          const Text(
            'This payment has been sent for approval. It cannot be added to a Cash Receipt Voucher and posted until an approver approves it. '
            'It stays in Pending collections as "Awaiting approval" until then.',
            style: TextStyle(fontSize: 13, height: 1.4),
          ),
        ]),
      ),
      actions: [ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary), onPressed: () => Navigator.of(ctx).pop(), child: const Text('OK'))],
    ),
  );
}
