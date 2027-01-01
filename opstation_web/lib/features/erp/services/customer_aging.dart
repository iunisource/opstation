import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/format/money.dart';
import '../../../core/theme/app_theme.dart';
import 'voucher_pdf.dart';

/// A customer's aging as of today, from the same RPCs as the Customer Aging report, Customer 360
/// and the ledger popup, so the buckets cannot drift from those screens.
/// rpc_customer_aging returns five buckets: cur (0-30), b1 (31-60), b2 (61-90), b3 (91-120), b4 (120+).
class CustomerAgingData {
  double cur = 0, b1 = 0, b2 = 0, b3 = 0, b4 = 0, net = 0;
  final List<Map<String, dynamic>> items = [];
  String? error;

  static Future<CustomerAgingData> fetch(String orgId, String customerId, {bool withDetail = true}) async {
    final d = CustomerAgingData();
    try {
      final client = Supabase.instance.client;
      final params = {'p_org_id': orgId, 'p_as_of': DateFormat('yyyy-MM-dd').format(DateTime.now())};
      final agg = await client.rpc('rpc_customer_aging', params: params) as List;
      for (final a in agg) {
        if ((a as Map)['customer_id'] == customerId) {
          d.cur = (a['cur'] as num?)?.toDouble() ?? 0;
          d.b1 = (a['b1'] as num?)?.toDouble() ?? 0;
          d.b2 = (a['b2'] as num?)?.toDouble() ?? 0;
          d.b3 = (a['b3'] as num?)?.toDouble() ?? 0;
          d.b4 = (a['b4'] as num?)?.toDouble() ?? 0;
          d.net = (a['total'] as num?)?.toDouble() ?? 0;
          break;
        }
      }
      if (withDetail) {
        try {
          final det = await client.rpc('rpc_customer_aging_detail', params: params) as List;
          for (final m in det) {
            if ((m as Map)['customer_id'] != customerId) continue;
            d.items.add({
              'voucher': (m['reference_number'] as String?) ?? '-',
              'date': DateTime.tryParse('${m['ref_date']}'),
              'amount': (m['open_amt'] as num?)?.toDouble() ?? 0,
              'age': (m['age_days'] as num?)?.toInt() ?? 0,
            });
          }
          d.items.sort((a, b) => (b['age'] as int).compareTo(a['age'] as int));
        } catch (_) {}
      }
    } catch (e) {
      d.error = '$e';
    }
    return d;
  }

  VoucherAging toVoucherAging() => VoucherAging(
      cur: cur, b1: b1, b2: b2, b3: b3, b4: b4, balance: net, asOf: DateFormat('d MMM yyyy').format(DateTime.now()));
}

/// The Aging popup used on Delivery Orders and Sales Invoices.
Future<void> showCustomerAgingDialog(BuildContext context, {required String orgId, required String? customerId, required String customerName}) async {
  if (customerId == null) {
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('This document has no customer.')));
    return;
  }
  // Fetch first, then show (a spinner dialog that is popped by the wrong navigator would leave a white screen).
  final d = await CustomerAgingData.fetch(orgId, customerId);
  if (!context.mounted) return;
  Widget bucket(String label, double v, Color c) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(color: c.withOpacity(0.08), borderRadius: BorderRadius.circular(8), border: Border.all(color: c.withOpacity(0.35))),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
          const SizedBox(height: 3),
          Text('Rs. ${money(v)}', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c)),
        ]),
      );
  await showDialog<void>(
    context: context,
    builder: (dialogCtx) => AlertDialog(
      title: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        Text('Aging — $customerName', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
        Text('As of ${DateFormat('d MMM yyyy').format(DateTime.now())}',
            style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary, fontWeight: FontWeight.w400)),
      ]),
      content: SizedBox(
        width: 520,
        child: d.error != null
            ? Text('Could not load aging: ${d.error}', style: const TextStyle(fontSize: 12, color: AppTheme.danger))
            : SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                LayoutBuilder(builder: (_, c) {
                  final w = c.maxWidth.isFinite ? (c.maxWidth - 10) / 2 : 150.0;
                  return Wrap(spacing: 10, runSpacing: 10, children: [
                    SizedBox(width: w, child: bucket('Current (0–30)', d.cur, Colors.green.shade700)),
                    SizedBox(width: w, child: bucket('31–60 days', d.b1, Colors.orange)),
                    SizedBox(width: w, child: bucket('61–90 days', d.b2, Colors.deepOrange)),
                    SizedBox(width: w, child: bucket('91–120 days', d.b3, Colors.red.shade600)),
                    SizedBox(width: w, child: bucket('120+ days', d.b4, AppTheme.danger)),
                  ]);
                }),
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(color: AppTheme.background, borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.border)),
                  child: Row(children: [
                    const Text('Total Outstanding', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
                    const Spacer(),
                    Text('Rs. ${money(d.net)}',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: d.net > 0 ? AppTheme.danger : Colors.green.shade700)),
                  ]),
                ),
                if (d.items.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  const Text('Open documents', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
                  const SizedBox(height: 6),
                  for (final it in d.items)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Row(children: [
                        SizedBox(width: 104, child: Text(it['voucher'] as String,
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis)),
                        Expanded(child: Text(it['date'] == null ? '-' : DateFormat('d MMM yy').format(it['date'] as DateTime),
                            style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary))),
                        Text('${it['age']}d  ',
                            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700,
                                color: (it['age'] as int) > 60 ? AppTheme.danger : (it['age'] as int) > 30 ? Colors.deepOrange : AppTheme.textSecondary)),
                        Text('Rs. ${money(it['amount'] as double)}', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                      ]),
                    ),
                ],
              ])),
      ),
      actions: [TextButton(onPressed: () => Navigator.of(dialogCtx).pop(), child: const Text('Close'))],
    ),
  );
}
