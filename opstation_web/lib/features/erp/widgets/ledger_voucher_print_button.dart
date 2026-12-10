import 'package:flutter/material.dart';
import '../../../core/utils/friendly_error.dart';
import '../services/ledger_voucher_print.dart';

/// "Print / PDF" button for the invoice modal opened from a customer / supplier ledger.
/// Shows nothing for entries that have no printable invoice (receipts, journals, POS…).
class LedgerVoucherPrintButton extends StatefulWidget {
  final String type;
  final String? id;
  final String? orgId;
  final String orgName;
  const LedgerVoucherPrintButton({super.key, required this.type, required this.id, required this.orgId, required this.orgName});

  @override
  State<LedgerVoucherPrintButton> createState() => _LedgerVoucherPrintButtonState();
}

class _LedgerVoucherPrintButtonState extends State<LedgerVoucherPrintButton> {
  bool _busy = false;

  Future<void> _go() async {
    final id = widget.id, org = widget.orgId;
    if (_busy || id == null || id.isEmpty || org == null) return;
    setState(() => _busy = true);
    try {
      await LedgerVoucherPrint.run(type: widget.type, id: id, orgId: org, orgName: widget.orgName);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('Could not prepare the PDF', e))));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!LedgerVoucherPrint.supports(widget.type)) return const SizedBox.shrink();
    return OutlinedButton.icon(
      onPressed: _busy ? null : _go,
      icon: _busy ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.print_outlined, size: 16),
      label: const Text('Print / PDF', style: TextStyle(fontSize: 12)),
      style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8)),
    );
  }
}
