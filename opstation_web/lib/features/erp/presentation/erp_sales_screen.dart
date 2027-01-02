import 'dart:convert';
import 'dart:async';
import 'package:flutter/material.dart';
import '../../../core/widgets/saving_overlay.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/utils/voucher_audit_policy.dart';
import 'package:intl/intl.dart';
import '../../../core/format/money.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/audit_label.dart';
import '../widgets/schemes_banner.dart';
import '../widgets/bulk_print_invoices.dart';
import '../widgets/erp_look.dart';
import '../widgets/remarks_field.dart';
import '../services/pack_cols.dart';
import '../services/customer_aging.dart';
import '../../../core/permissions/access_control.dart';
import '../../../core/widgets/pulse_attention.dart';
import '../../../core/search/text_search.dart';
import '../../../core/layout/main_layout.dart';
import '../../../core/layout/collapsible_list_pane.dart';
import '../../auth/auth_controller.dart';
import '../services/customer_discounts.dart';
import '../services/scheme_incentive.dart';
import '../services/voucher_pdf.dart';
import '../services/voucher_meta.dart';
import '../services/batch_tracking.dart';
import '../widgets/opening_date_guard.dart';
import '../../../core/widgets/product_picker.dart';
import '../../../core/widgets/scan_bar.dart';
import '../../../core/widgets/carton_scan.dart';
import '../../../core/widgets/scan_feedback.dart';
import '../widgets/voucher_docs_panel.dart';
import '../widgets/voucher_remarks_panel.dart';
import '../../../core/utils/friendly_error.dart';
import 'package:opstation_web/core/widgets/branch_empty_hint.dart';
import 'package:opstation_web/core/widgets/voucher_sort.dart';
import '../../../core/format/time_format.dart';
import '../../../core/widgets/adaptive_header_row.dart';
import '../../../core/widgets/voucher_filter_pill.dart';
import '../../../core/utils/do_list_filter.dart';
import '../../../core/utils/line_order.dart';
import '../services/voucher_prefix.dart';

// ─── Shared helpers ──────────────────────────────────────────────────────────

/// Default cap for how many recent vouchers a list loads at once. With high
/// daily volume the full table can be huge, so lists load the most recent slice
/// and rely on server-side search (below) to reach older records on demand.
const int kSalesRecentCap = 500;

/// Sanitize free-text search for use in PostgREST filters (strip characters that
/// would break the filter grammar). Returns '' when nothing usable remains.
String sanitizeSearch(String q) =>
    q.trim().replaceAll(RegExp(r'[(),%*]'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();

/// Resolve customer ids whose shop name or code matches [q] (server-side), so a
/// voucher list can find rows by customer even though the name lives in a joined
/// table. Best-effort: returns [] on any error.
Future<List<String>> matchCustomerIds(String orgId, String q) async {
  final s = sanitizeSearch(q);
  if (s.isEmpty) return const [];
  try {
    final rows = await Supabase.instance.client
        .from('customers').select('id').eq('org_id', orgId)
        .or('shop_name.ilike.%$s%,code.ilike.%$s%').limit(80);
    return [for (final r in rows as List) r['id'] as String];
  } catch (_) { return const []; }
}

/// Resolve sales_order ids whose voucher number matches [q] (server-side), so a
/// DO/SI list can be searched by its parent SO number. Best-effort.
Future<List<String>> matchSalesOrderIds(String orgId, String q) async {
  final s = sanitizeSearch(q);
  if (s.isEmpty) return const [];
  try {
    final rows = await Supabase.instance.client
        .from('sales_orders').select('id').eq('org_id', orgId)
        .ilike('voucher_number', '%$s%').limit(200);
    return [for (final r in rows as List) r['id'] as String];
  } catch (_) { return const []; }
}

/// Ids of vouchers (of [voucherType]) whose Internal Remarks thread contains [q].
Future<List<String>> matchVoucherIdsByRemark(String orgId, String voucherType, String q) async {
  final s = sanitizeSearch(q);
  if (s.isEmpty) return const [];
  try {
    final rows = await Supabase.instance.client
        .from('voucher_remarks').select('voucher_id').eq('org_id', orgId)
        .eq('voucher_type', voucherType).ilike('remark', '%$s%').limit(100);
    return {for (final r in rows as List) r['voucher_id'] as String}.toList();
  } catch (_) { return const []; }
}

/// Merge several result lists into one, de-duplicated by id, newest first,
/// capped. created_at is ISO-8601 so string compare orders correctly.
List<Map<String, dynamic>> mergeVouchersById(List<List> parts, {int cap = kSalesRecentCap}) {
  final byId = <String, Map<String, dynamic>>{};
  for (final part in parts) {
    for (final r in part) {
      final m = Map<String, dynamic>.from(r as Map);
      final id = m['id'] as String?;
      if (id != null) byId[id] = m;
    }
  }
  final list = byId.values.toList()
    ..sort((a, b) => '${b['created_at']}'.compareTo('${a['created_at']}'));
  return list.length > cap ? list.sublist(0, cap) : list;
}

/// Timestamp for inventory movements: the VOUCHER's date (so the inventory
/// ledger posts on the date the voucher carries, not the running date),
/// combined with the current local time-of-day so same-day entries keep
/// their true ordering. Falls back to now if the voucher has no date.
String movedAtForVoucher(String? voucherDate) {
  final nowL = DateTime.now();
  final d = voucherDate == null ? null : DateTime.tryParse(voucherDate);
  if (d == null) return nowL.toUtc().toIso8601String();
  return DateTime(d.year, d.month, d.day, nowL.hour, nowL.minute, nowL.second)
      .toUtc()
      .toIso8601String();
}

/// Returns null on success OR when there's nothing meaningful to bank (e.g.
/// legacy numeric-only voucher numbers from before the TYPE-YYYY-NNNN scheme).
/// Returns a human-readable failure reason only for *actual* DB errors so the
/// caller can surface it in a snack.
Future<String?> _bankCancelledVoucherNumber({
  required String? orgId,
  required String? branchId,
  required String voucherNumber,
}) async {
  if (orgId == null || orgId.isEmpty) return 'org missing';
  if (voucherNumber.isEmpty) return null; // nothing to bank
  final parts = voucherNumber.split('-');
  if (parts.length < 3) {
    // Legacy format (e.g. plain "11") — not tracked in voucher_sequences,
    // nothing to reuse against. Skip silently.
    // ignore: avoid_print
    print('[VoucherBank] $voucherNumber is legacy format, skipping');
    return null;
  }
  // Only Sales Order numbers are reused. DO and SI numbers stay reserved (a gap = a voided document).
  if (parts[parts.length - 3] != 'SO') return null;
  final year = int.tryParse(parts[parts.length - 2]);
  final number = int.tryParse(parts[parts.length - 1]);
  if (year == null || number == null) {
    // ignore: avoid_print
    print('[VoucherBank] $voucherNumber not numeric, skipping');
    return null;
  }
  try {
    await Supabase.instance.client.from('voucher_cancelled_numbers').insert({
      'id': 'cancel_${DateTime.now().millisecondsSinceEpoch}',
      'org_id': orgId,
      'branch_id': branchId,
      'voucher_type': 'SO',
      'year': year,
      'number': number,
    });
    // ignore: avoid_print
    print('[VoucherBank] $voucherNumber banked for reuse');
    return null;
  } on PostgrestException catch (e) {
    // 23505 = this number is already banked for reuse (e.g. it was banked when the voucher was
    // cancelled earlier). That is the outcome we want, so it is not an error.
    if (e.code == '23505') {
      // ignore: avoid_print
      print('[VoucherBank] $voucherNumber already banked');
      return null;
    }
    // ignore: avoid_print
    print('[VoucherBank] failed to bank $voucherNumber: $e');
    return e.toString().split('\n').first;
  } catch (e) {
    // ignore: avoid_print
    print('[VoucherBank] failed to bank $voucherNumber: $e');
    return e.toString().split('\n').first;
  }
}

// ─── Sales Orders (Master-Detail) ────────────────────────────────────────────


// Up to 4 decimals, trailing zeros trimmed, with thousands separators — for
// read-only display of quantities, unit prices and totals on vouchers.
final NumberFormat _num4 = NumberFormat('#,##0.####');
String _n4(num? v) => _num4.format((v ?? 0).toDouble());
// Plain (no grouping) up-to-4-decimal string for editable field values, so the
// text parses straight back with double.tryParse.
String _plain4(num? v) {
  final d = (v ?? 0).toDouble();
  var s = d.toStringAsFixed(4);
  if (s.contains('.')) {
    while (s.endsWith('0')) { s = s.substring(0, s.length - 1); }
    if (s.endsWith('.')) s = s.substring(0, s.length - 1);
  }
  return s;
}

// ── Scheme eligibility + selection helpers (shared by SO and SI) ──────────
// Reasons a scheme is blocked for this customer's standing (empty = eligible).
// `status` is the jsonb from scheme_customer_eligibility.
List<String> schemeBlockReasons(Map<String, dynamic> scheme, Map<String, dynamic>? status) {
  if (status == null || status['unknown'] == true) return const [];
  final reasons = <String>[];
  final agingDays = (scheme['block_aging_days'] as num?)?.toInt();
  if (agingDays != null && agingDays > 0 && status['over_$agingDays'] == true) {
    reasons.add('Customer has unpaid dues older than $agingDays days');
  }
  if (scheme['block_over_limit'] == true) {
    final out = (status['outstanding'] as num?)?.toDouble() ?? 0;
    final lim = (status['credit_limit'] as num?)?.toDouble() ?? 0;
    if (lim > 0 && out > lim) {
      reasons.add('Customer is over credit limit (outstanding ${_n4(out)} > limit ${_n4(lim)})');
    }
  }
  return reasons;
}

bool canOverrideScheme(Map<String, dynamic> scheme, WebUser? user) {
  if (scheme['overridable'] != true) return false;
  final r = user?.role;
  if (r == WebUserRole.masterAdmin || r == WebUserRole.admin || r == WebUserRole.superAdmin) return true;
  final ids = ((scheme['override_user_ids'] as String?) ?? '')
      .split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toSet();
  return user?.id != null && ids.contains(user!.id);
}

void showSchemeSuccess(BuildContext context, String msg) {
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
    content: Row(children: [
      const Icon(Icons.check_circle, color: Colors.white, size: 20),
      const SizedBox(width: 10),
      Expanded(child: Text(msg, style: const TextStyle(fontWeight: FontWeight.w600))),
    ]),
    backgroundColor: AppTheme.success,
    behavior: SnackBarBehavior.floating,
    duration: const Duration(seconds: 3),
  ));
}

/// Generic scheme picker: search box, per-scheme description + benefit summary,
/// and eligibility gating (hard-blocked schemes can't be selected; overridable
/// ones can, with a visible override note). Returns the chosen schemes, or null
/// if cancelled.
Future<List<Map<String, dynamic>>?> showSchemeSelectionDialog({
  required BuildContext context,
  required List<Map<String, dynamic>> schemes,
  required Map<String, dynamic>? eligibility,
  required WebUser? user,
  required String Function(Map<String, dynamic>) benefitLabel,
  required String note,
}) async {
  final selected = <String, bool>{};
  for (final s in schemes) {
    final id = s['scheme_id'] as String;
    final blocked = schemeBlockReasons(s, eligibility).isNotEmpty;
    selected[id] = !blocked; // eligible ones pre-checked; blocked start off
  }
  String query = '';
  final chosen = await showDialog<List<Map<String, dynamic>>>(
    context: context,
    builder: (ctx) => StatefulBuilder(builder: (ctx, setLocal) {
      final list = schemes.where((s) {
        if (query.trim().isEmpty) return true;
        final q = query.toLowerCase();
        return '${s['name'] ?? ''} ${s['description'] ?? ''}'.toLowerCase().contains(q);
      }).toList();
      return AlertDialog(
        title: const Row(children: [Icon(Icons.local_offer_outlined, color: AppTheme.primary), SizedBox(width: 8), Text('Schemes')]),
        content: SizedBox(width: 480, child: Column(mainAxisSize: MainAxisSize.min, children: [
          Align(alignment: Alignment.centerLeft, child: Text(note, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
          const SizedBox(height: 8),
          TextField(
            decoration: const InputDecoration(hintText: 'Search schemes...', prefixIcon: Icon(Icons.search, size: 18), isDense: true, border: OutlineInputBorder()),
            onChanged: (v) => setLocal(() => query = v),
          ),
          const SizedBox(height: 8),
          Flexible(child: list.isEmpty
              ? const Padding(padding: EdgeInsets.all(16), child: Text('No schemes match.', style: TextStyle(color: AppTheme.textSecondary)))
              : ListView(shrinkWrap: true, children: list.map((s) {
                  final id = s['scheme_id'] as String;
                  final reasons = schemeBlockReasons(s, eligibility);
                  final blocked = reasons.isNotEmpty;
                  final canOverride = blocked && canOverrideScheme(s, user);
                  final hardBlocked = blocked && !canOverride;
                  final desc = (s['description'] as String?)?.trim() ?? '';
                  return Container(
                    margin: const EdgeInsets.only(bottom: 6),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: blocked ? Colors.orange.withOpacity(0.4) : AppTheme.border),
                      color: hardBlocked ? Colors.grey.withOpacity(0.05) : Colors.white,
                    ),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      CheckboxListTile(
                        value: selected[id] ?? false,
                        onChanged: hardBlocked ? null : (v) => setLocal(() => selected[id] = v ?? false),
                        controlAffinity: ListTileControlAffinity.leading,
                        dense: true,
                        title: Text(s['name'] as String? ?? 'Scheme', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                        subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          if (desc.isNotEmpty) Text(desc, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                          Text(benefitLabel(s), style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500)),
                        ]),
                      ),
                      if (blocked) Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 12, 8),
                        child: Row(children: [
                          Icon(hardBlocked ? Icons.block : Icons.warning_amber_rounded, size: 15, color: hardBlocked ? AppTheme.danger : Colors.orange),
                          const SizedBox(width: 6),
                          Expanded(child: Text(
                            (hardBlocked ? 'Not eligible: ' : 'Override: ') + reasons.join('; '),
                            style: TextStyle(fontSize: 11.5, color: hardBlocked ? AppTheme.danger : Colors.deepOrange, fontWeight: FontWeight.w500),
                          )),
                        ]),
                      ),
                    ]),
                  );
                }).toList())),
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Not now')),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, schemes.where((s) => selected[s['scheme_id']] == true).toList()),
            child: const Text('Apply selected'),
          ),
        ],
      );
    }),
  );
  return chosen;
}

/// Opens a linked document, but only when the user's grants cover that screen.
void _openDoc(BuildContext context, WidgetRef ref, String route, String label, String? id) {
  if (id == null) return;
  final r = ref.read(currentUserProvider)?.role;
  var ok = r == WebUserRole.admin || r == WebUserRole.masterAdmin || r == WebUserRole.superAdmin;
  if (!ok) {
    final access = ref.read(accessSyncProvider);
    final branchId = ref.read(selectedBranchProvider)?['id'] as String?;
    ok = access != null && access.canAccessRouteAt(route, branchId);
  }
  if (!ok) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text("You don't have access to $label.")));
    return;
  }
  context.go('$route?focus=$id');
}

/// One alert shown at the credit-limit / overdue-aging check, with the figures
/// that are saved in the override trail if the user proceeds.
class CreditIssue {
  final String type; // 'credit_limit' | 'aging'
  final String title;
  final String detail;
  final double? creditLimit, outstanding, agedAmount;
  final int? agedCount, agedDays;
  const CreditIssue(this.type, this.title, this.detail,
      {this.creditLimit, this.outstanding, this.agedAmount, this.agedCount, this.agedDays});
}

/// Result of the credit / aging check. [proceed] false = user cancelled.
/// When the user proceeded over an alert, [save] writes the override trail.
class BalanceAlertOutcome {
  final bool proceed;
  final List<CreditIssue> issues;
  final String? reasonCode, reasonNote;
  final String customerId, customerName;
  const BalanceAlertOutcome(this.proceed,
      {this.issues = const [], this.reasonCode, this.reasonNote, this.customerId = '', this.customerName = ''});

  /// Saves who overrode what, when and why. Returns false if it could not be
  /// saved (the Delivery Order itself is not rolled back).
  Future<bool> save({
    required String orgId, String? branchId,
    required String doId, required String doNumber,
    required String? userId, required String? userName,
  }) async {
    if (issues.isEmpty || reasonCode == null) return true;
    try {
      await Supabase.instance.client.from('balance_alert_overrides').insert([
        for (final i in issues)
          {
            'org_id': orgId, 'branch_id': branchId,
            'delivery_order_id': doId, 'do_number': doNumber,
            'customer_id': customerId, 'customer_name': customerName,
            'issue_type': i.type,
            'credit_limit': i.creditLimit, 'outstanding': i.outstanding,
            'over_by': (i.creditLimit != null && i.outstanding != null) ? i.outstanding! - i.creditLimit! : null,
            'aged_amount': i.agedAmount, 'aged_invoice_count': i.agedCount, 'aged_days': i.agedDays,
            'reason_code': reasonCode, 'reason_note': (reasonNote ?? '').trim().isEmpty ? null : reasonNote!.trim(),
            'overridden_by': userId, 'overridden_by_name': userName,
          }
      ]);
      return true;
    } catch (_) {
      return false;
    }
  }
}

const kOverrideReasons = <String>[
  'Payment promised this week',
  'Cheque in clearing',
  'Owner approved',
  'Other',
];

/// Checks the credit limit and overdue aging for a customer before a Delivery
/// Order is created. `proceed` is false if the user cancels at the alert. If
/// they proceed over an alert they must give a reason, which is saved with
/// their name and the time (see [BalanceAlertOutcome.save]). Reuses the
/// Customer Aging RPCs so the figures match the Customer Aging screen exactly.
/// Controlled by the org-level toggles in Admin Settings (app_config).
Future<BalanceAlertOutcome> passesCreditAndAgingCheck(
    BuildContext dctx, String orgId, String? customerId, String customerName) async {
  const ok = BalanceAlertOutcome(true);
  if (customerId == null) return ok; // walk-in / no customer
  final client = Supabase.instance.client;

  // 1) Read the org toggles.
  bool creditOn = false, agingOn = false;
  int agingDays = 0;
  try {
    final cfg = await client
        .from('app_config')
        .select('key, value')
        .eq('org_id', orgId);
    final map = {
      for (final r in cfg as List)
        r['key'] as String: (r['value'] as String? ?? '')
    };
    creditOn = map['org.credit_limit_alert'] == 'true';
    agingOn = map['org.aging_alert'] == 'true';
    agingDays = int.tryParse(map['org.aging_alert_days'] ?? '') ?? 0;
  } catch (_) {}
  if (!creditOn && !agingOn) return ok;

  final fmt = NumberFormat('#,##0');
  final asOf = DateFormat('yyyy-MM-dd').format(DateTime.now());
  final params = {'p_org_id': orgId, 'p_as_of': asOf};
  final issues = <CreditIssue>[];

  // 2) Credit limit: outstanding (GL-true 1210 balance) vs customers.credit_limit.
  if (creditOn) {
    double creditLimit = 0;
    try {
      final c = await client
          .from('customers')
          .select('credit_limit')
          .eq('id', customerId)
          .maybeSingle();
      creditLimit = (c?['credit_limit'] as num?)?.toDouble() ?? 0;
    } catch (_) {}
    if (creditLimit > 0) {
      double balance = 0;
      try {
        final agg = await client.rpc('rpc_customer_aging', params: params) as List;
        for (final a in agg) {
          if ((a as Map)['customer_id'] == customerId) {
            balance = (a['total'] as num?)?.toDouble() ?? 0;
            break;
          }
        }
      } catch (_) {}
      if (balance > creditLimit) {
        issues.add(CreditIssue(
          'credit_limit',
          'Credit limit exceeded',
          'Limit ${fmt.format(creditLimit)}  •  Outstanding ${fmt.format(balance)}  •  '
              'Over by ${fmt.format(balance - creditLimit)}',
          creditLimit: creditLimit,
          outstanding: balance,
        ));
      }
    }
  }

  // 3) Aging: any open invoice aged at/beyond the threshold.
  if (agingOn && agingDays > 0) {
    double agedAmt = 0;
    int agedCount = 0, oldest = 0;
    try {
      final det = await client.rpc('rpc_customer_aging_detail', params: params) as List;
      for (final d in det) {
        final m = d as Map;
        if (m['customer_id'] != customerId) continue;
        final age = (m['age_days'] as num?)?.toInt() ?? 0;
        final amt = (m['open_amt'] as num?)?.toDouble() ?? 0;
        if (age >= agingDays && amt > 0) {
          agedAmt += amt;
          agedCount++;
          if (age > oldest) oldest = age;
        }
      }
    } catch (_) {}
    if (agedCount > 0) {
      issues.add(CreditIssue(
        'aging',
        'Overdue aging',
        '$agedCount invoice(s) totaling ${fmt.format(agedAmt)} aged $agingDays+ days  •  '
            'oldest $oldest days',
        agedAmount: agedAmt,
        agedCount: agedCount,
        agedDays: agingDays,
      ));
    }
  }

  if (issues.isEmpty) return ok;
  if (!dctx.mounted) return const BalanceAlertOutcome(false);

  // 4) Overridable alert: a reason is required to proceed.
  String? reason;
  final noteCtrl = TextEditingController();
  String? error;
  final proceed = await showDialog<bool>(
    context: dctx,
    barrierDismissible: false,
    builder: (adCtx) => StatefulBuilder(
      builder: (adCtx, setD) => AlertDialog(
        title: Row(children: const [
          Icon(Icons.warning_amber_rounded, color: AppTheme.danger),
          SizedBox(width: 10),
          Text('Credit / Aging Alert'),
        ]),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(customerName,
                  style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14)),
              const SizedBox(height: 12),
              for (final iss in issues) ...[
                Text(iss.title,
                    style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 13,
                        color: AppTheme.danger)),
                const SizedBox(height: 2),
                Text(iss.detail,
                    style: const TextStyle(
                        fontSize: 12.5, color: AppTheme.textSecondary, height: 1.35)),
                const SizedBox(height: 12),
              ],
              const Text('Reason for overriding (saved with your name and the time)',
                  style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
              const SizedBox(height: 6),
              DropdownButtonFormField<String>(
                value: reason,
                isExpanded: true,
                isDense: true,
                hint: const Text('Choose a reason'),
                decoration: const InputDecoration(border: OutlineInputBorder(), isDense: true),
                items: [for (final r in kOverrideReasons) DropdownMenuItem(value: r, child: Text(r))],
                onChanged: (v) => setD(() { reason = v; error = null; }),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: noteCtrl,
                decoration: InputDecoration(
                  border: const OutlineInputBorder(),
                  isDense: true,
                  hintText: reason == 'Other' ? 'Write the reason (required)' : 'Note (optional)',
                ),
                onChanged: (_) { if (error != null) setD(() => error = null); },
              ),
              if (error != null) ...[
                const SizedBox(height: 6),
                Text(error!, style: const TextStyle(color: AppTheme.danger, fontSize: 12)),
              ],
              const SizedBox(height: 12),
              const Text('Create this Delivery Order anyway?',
                  style: TextStyle(fontSize: 12.5)),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(adCtx, rootNavigator: true).pop(false),
              child: const Text('Cancel')),
          ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger),
              onPressed: () {
                if (reason == null) { setD(() => error = 'Choose a reason to continue'); return; }
                if (reason == 'Other' && noteCtrl.text.trim().isEmpty) {
                  setD(() => error = 'Write the reason');
                  return;
                }
                Navigator.of(adCtx, rootNavigator: true).pop(true);
              },
              child: const Text('Proceed anyway')),
        ],
      ),
    ),
  );
  final note = noteCtrl.text;
  noteCtrl.dispose();
  if (proceed != true) return const BalanceAlertOutcome(false);
  return BalanceAlertOutcome(true,
      issues: issues, reasonCode: reason, reasonNote: note,
      customerId: customerId, customerName: customerName);
}

class ErpSalesScreen extends ConsumerStatefulWidget {
  const ErpSalesScreen({super.key, this.focusId});
  final String? focusId;
  @override
  ConsumerState<ErpSalesScreen> createState() => _ErpSalesScreenState();
}

class _ErpSalesScreenState extends ConsumerState<ErpSalesScreen> {
  List<Map<String, dynamic>> _orders = [];
  String? _selectedId;
  Map<String, dynamic> _detail = {};
  List<Map<String, dynamic>> _items = [];
  List<Map<String, dynamic>> _products = [];
  bool _hideGroupsEnabled = false;
  Map<String, Set<String>> _hiddenByBranch = {};
  List<Map<String, dynamic>> _uoms = [];
  List<Map<String, dynamic>> _customers = [];
  VoucherMeta _meta = VoucherMeta();
  bool _listLoading = true;
  bool _detailLoading = false;
  bool _datesEditable = false;
  String _search = '';
  String _statusFilter = 'all';

  // inline add row
  String? _addProductId;
  PackInfo _pack = PackInfo.none; // branch's optional Master Pack columns (org.so_print_cols)
  bool _showPrices = false; // org.so_show_prices: show the product profile's sale price on the order
  Map<String, double> _prices = {}; // product id -> selling price from the product profile
  double _rateOf(Map it) => _prices['${it['product_id']}'] ?? 0;
  double _valueOf(Map it) => _rateOf(it) * ((_soLiveQtyOf(it))?.toDouble() ?? 0);
  String? _addUomId;
  final _addQtyCtrl = TextEditingController(text: '1');
  final _addQtyFocus = FocusNode();
  // FOC (free-of-cost) add-row + org toggle
  String? _focProductId;
  String? _focUomId;
  final _focQtyCtrl = TextEditingController(text: '1');
  final _focQtyFocus = FocusNode();
  Timer? _searchDebounce;
  bool _focEnabled = false;
  bool _schemesEnabled = false; // org.schemes_enabled — FOC schemes on the SO
  bool _schemeBusy = false;
  Timer? _schemeHintTimer;
  int _schemeAvail = 0;        // schemes that apply now and are not on the order yet
  String _schemeAvailSig = ''; // which ones (so the button only pulses for NEW ones)
  String _schemeSeenSig = '';  // what the user has already opened the dialog for
  List<Map<String, dynamic>> _appliedSchemes = []; // scheme_redemptions on this SO
  // inline edit
  final Map<String, TextEditingController> _qtyControllers = {};
  // SO line qty: the total follows every keystroke; the save is debounced and also runs on Done / tap-out.
  final Map<String, double> _soPersistedQty = {};
  final Map<String, Timer> _soQtyTimers = {};
  final Set<String> _soQtySaving = {};
  final Set<String> _soQtyRerun = {};
  bool _hasDo = false; // true if any Delivery Order exists against this SO (cascade lock)
  List<String> _doRefs = []; // DO voucher numbers against this SO (for messages)
  String? _linkedDoId; // most recent active DO id, for the jump-to-DO button
  String? _linkedSoSiId; // live SI of that DO (read-only lookup, for the flow step)

  @override
  void initState() { super.initState(); _loadList(); _loadMeta(); if (widget.focusId != null) _loadDetail(widget.focusId!); }

  @override
  void dispose() {
    _schemeHintTimer?.cancel();
    _searchDebounce?.cancel();
    for (final t in _soQtyTimers.values) { t.cancel(); }
    _addQtyCtrl.dispose();
    _addQtyFocus.dispose();
    _focQtyCtrl.dispose();
    _focQtyFocus.dispose();
    for (final c in _qtyControllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  String? get _branchId => ref.read(selectedBranchProvider)?['id'] as String?;
  String? get _orgId => ref.read(currentUserProvider)?.orgId;
  List<Map<String, dynamic>> get _visibleProducts {
    if (!_hideGroupsEnabled) return _products;
    final bid = ref.read(selectedBranchProvider)?['id'] as String?;
    final hidden = bid == null ? null : _hiddenByBranch[bid];
    if (hidden == null || hidden.isEmpty) return _products;
    return _products.where((p) => !hidden.contains(p['product_main_group'])).toList();
  }

  Future<void> _loadMeta() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final client = Supabase.instance.client;
      final p = await client.from('products').select('id, name, sku, base_uom_id, selling_price, product_main_group').eq('org_id', orgId).eq('is_active', true).order('name').limit(10000);
      final u = await client.from('uoms').select().eq('org_id', orgId).order('name');
      bool focOn = false; bool schemesOn = false;
      try {
        final cfg = await client.from('app_config').select('key,value')
            .eq('org_id', orgId).inFilter('key', ['org.foc_enabled', 'org.schemes_enabled']);
        for (final r in cfg as List) {
          if (r['key'] == 'org.foc_enabled') focOn = (r['value'] as String?) == 'true';
          if (r['key'] == 'org.schemes_enabled') schemesOn = (r['value'] as String?) == 'true';
        }
      } catch (_) {}
      bool hideOn = false; final Map<String, Set<String>> hiddenBy = {};
      try {
        final hc = await client.from('app_config').select('value').eq('org_id', orgId).eq('key', 'org.hide_main_groups_by_branch').maybeSingle();
        hideOn = (hc?['value'] as String?) == 'true';
        if (hideOn) {
          final hr = await client.from('branch_hidden_main_groups').select('branch_id, main_group').eq('org_id', orgId);
          for (final r in hr as List) { (hiddenBy[r['branch_id'] as String] ??= <String>{}).add(r['main_group'] as String); }
        }
      } catch (_) {}
      if (mounted) setState(() { _products = List<Map<String,dynamic>>.from(p); _uoms = List<Map<String,dynamic>>.from(u); _focEnabled = focOn; _schemesEnabled = schemesOn; _hideGroupsEnabled = hideOn; _hiddenByBranch = hiddenBy; });
      _ensureCustomers();
    } catch (_) {}
  }

  Future<void>? _customersFuture;
  // Returns immediately if loaded; otherwise awaits the single in-flight load so
  // opening the picker early waits for customers instead of showing an empty list.
  Future<void> _ensureCustomers() {
    if (_customers.isNotEmpty) return Future.value();
    return _customersFuture ??= _loadCustomersNow();
  }
  Future<void> _loadCustomersNow() async {
    final orgId = _orgId; if (orgId == null) return;
    try {
      final client = Supabase.instance.client;
      final List<Map<String, dynamic>> c = [];
      const pageSize = 1000;
      var offset = 0;
      while (true) {
        final page = await client.from('customers').select('id, shop_name, code')
            .eq('org_id', orgId).eq('is_active', true).order('shop_name')
            .range(offset, offset + pageSize - 1);
        c.addAll(List<Map<String, dynamic>>.from(page));
        if (page.length < pageSize) break;
        offset += pageSize;
      }
      if (mounted) setState(() { _customers = c; });
    } catch (_) {}
    _customersFuture = null;
  }

  Future<void> _loadList() async {
    final orgId = _orgId; final branchId = _branchId;
    if (orgId == null) return;
    const cols = '*, customers(shop_name, code)';
    try {
      final client = Supabase.instance.client;
      final s = sanitizeSearch(_search);
      List<Map<String, dynamic>> out;
      if (s.isEmpty) {
        // Default view: the most recent slice only (bounded, fast).
        var q = client.from('sales_orders').select(cols).eq('org_id', orgId);
        if (branchId != null) q = q.eq('branch_id', branchId);
        final res = await q.order('created_at', ascending: false).limit(kSalesRecentCap);
        out = List<Map<String, dynamic>>.from(res);
      } else {
        // Server-side search: voucher number OR matching customer, across the
        // whole table (not just the loaded slice).
        final custIds = await matchCustomerIds(orgId, s);
        final futures = <Future<dynamic>>[];
        var byNum = client.from('sales_orders').select(cols).eq('org_id', orgId);
        if (branchId != null) byNum = byNum.eq('branch_id', branchId);
        futures.add(byNum.ilike('voucher_number', '%$s%').order('created_at', ascending: false).limit(kSalesRecentCap));
        if (custIds.isNotEmpty) {
          var byCust = client.from('sales_orders').select(cols).eq('org_id', orgId);
          if (branchId != null) byCust = byCust.eq('branch_id', branchId);
          futures.add(byCust.inFilter('customer_id', custIds).order('created_at', ascending: false).limit(kSalesRecentCap));
        }
        final results = await Future.wait(futures);
        out = mergeVouchersById([for (final r in results) r as List]);
      }
      if (!mounted) return;
      setState(() { _orders = out; _listLoading = false; });
    } catch (_) { if (mounted) setState(() => _listLoading = false); }
  }

  Future<void> _loadDetail(String id) async {
    setState(() { _detailLoading = true; _selectedId = id; });
    try {
      final client = Supabase.instance.client;
      final orgId = _orgId ?? '';
      // Fire independent reads concurrently. The tolerant ones (config, linked
      // DOs, schemes) swallow their own errors so they can never fail the open.
      final orderF = client.from('sales_orders').select('*, customers(shop_name, code, address, contact_person, phone), branches(name)').eq('id', id).single();
      final itemsF = client.from('sales_order_items').select('*, products(name, sku), uoms(name, abbreviation)').eq('sales_order_id', id);
      final Future<dynamic> cfgF = client.from('app_config').select('value').eq('org_id', orgId).eq('key', 'org.voucher_dates_editable').maybeSingle().then<dynamic>((v) => v).catchError((_) => null);
      final Future<dynamic> doF = client.from('delivery_orders').select('id, voucher_number, is_voided, created_at').eq('so_id', id).order('created_at', ascending: false).then<dynamic>((v) => v).catchError((_) => const <dynamic>[]);
      final Future<dynamic> schF = client.from('scheme_redemptions').select('id, scheme_id, scheme_name, benefit_type, meta').eq('voucher_id', id).eq('voucher_type', 'SO').order('applied_at', ascending: true).then<dynamic>((v) => v).catchError((_) => const <dynamic>[]);

      final core = await Future.wait<dynamic>([orderF, itemsF]);
      final order = core[0] as Map<String, dynamic>;
      final items = LineOrder.byEntry(List<Map<String, dynamic>>.from(core[1] as List)); // lines stay in the order they were entered
      for (final t in _soQtyTimers.values) { t.cancel(); }
      _soQtyTimers.clear(); _soPersistedQty.clear();
      _qtyControllers.clear();
      for (final item in items) {
        _qtyControllers[item['id'] as String] = TextEditingController(text: _plain4((item['quantity'] as num?) ?? 1));
      }
      final meta = await VoucherMeta.fetch(
        orgId: orgId,
        customerId: order['customer_id'] as String?,
        createdById: order['created_by'] as String?,
      );
      final cc = await cfgF;
      final bool datesEd = (cc?['value'] as String?) == 'true';
      final active = ((await doF) as List).where((x) => x['is_voided'] != true).toList();
      final doRefs = [for (final x in active) (x['voucher_number'] as String? ?? '').trim()].where((s) => s.isNotEmpty).toList();
      final hasDo = active.isNotEmpty;
      final String? linkedDoId = active.isNotEmpty ? active.first['id'] as String? : null;
      final appliedSchemes = List<Map<String, dynamic>>.from((await schF) as List);
      String? linkedSiId;
      if (linkedDoId != null) {
        try {
          final si = await Supabase.instance.client.from('sales_invoices').select('id, is_voided').eq('do_id', linkedDoId).order('created_at', ascending: false);
          final live = (si as List).where((x) => x['is_voided'] != true).toList();
          if (live.isNotEmpty) linkedSiId = live.first['id'] as String?;
        } catch (_) {}
      }
      final packInfo = await PackInfo.load(orgId: orgId, branchId: order['branch_id'] as String?, cfgKey: 'org.so_print_cols',
          productIds: [for (final it in items) it['product_id']]);
      var showPrices = false;
      final prices = <String, double>{};
      try {
        final pc = await Supabase.instance.client.from('app_config').select('value, branch_id')
            .eq('org_id', orgId).eq('key', 'org.so_show_prices');
        for (final r in pc as List) {
          if (r['branch_id'] == null || '${r['branch_id']}'.isEmpty) showPrices = '${r['value']}'.trim() == 'true';
        }
        if (showPrices && items.isNotEmpty) {
          final pr = await Supabase.instance.client.from('products').select('id, selling_price')
              .inFilter('id', [for (final it in items) it['product_id'] as String]);
          for (final r in pr as List) { prices['${r['id']}'] = (r['selling_price'] as num?)?.toDouble() ?? 0; }
        }
      } catch (_) {}
      setState(() {
        _showPrices = showPrices;
        _prices = prices;
        _pack = packInfo;
        _linkedSoSiId = linkedSiId;
        _detail = Map<String,dynamic>.from(order);
        _items = List<Map<String,dynamic>>.from(items);
        _meta = meta;
        _hasDo = hasDo;
        _doRefs = doRefs;
        _linkedDoId = linkedDoId;
        _datesEditable = datesEd;
        _appliedSchemes = appliedSchemes;
        _detailLoading = false;
      });
      _scheduleSchemeHint();
    } catch (_) { setState(() => _detailLoading = false); }
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating));
  }

  Future<void> _pickDate() async {
    final cur = _detail['voucher_date'] != null ? DateTime.tryParse(_detail['voucher_date'] as String) : null;
    final picked = await showDatePicker(context: context, initialDate: cur ?? DateTime.now(),
        firstDate: DateTime(2020), lastDate: DateTime(2100));
    if (picked == null) return;
    final iso = DateFormat('yyyy-MM-dd').format(picked);
    try {
      await Supabase.instance.client.from('sales_orders').update({'voucher_date': iso}).eq('id', _detail['id']);
      if (mounted) setState(() => _detail['voucher_date'] = iso);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  bool get _isDraft => (_detail['status'] as String? ?? 'draft') == 'draft';
  bool get _isLocked => _detail['is_locked'] as bool? ?? false;
  bool get _canEdit => _isDraft && !_isLocked;
  bool get _isAdmin { final r = ref.read(currentUserProvider)?.role; return r == WebUserRole.masterAdmin || r == WebUserRole.admin; }
  bool get _canEditDate => (_datesEditable || _isAdmin) && !_isLocked;
  // Line items can be added/edited/deleted as long as no Delivery Order exists
  // against this SO (standalone) — even on a confirmed/locked SO, and even for
  // admins once a DO exists they are cascade-locked. Header fields stay on
  // _canEdit (draft only). Whole-SO delete has the same DO guard.
  bool get _canEditLines => !_hasDo && !_isLocked;
  // The customer (party) can be changed as long as no Delivery Order is linked
  // — even on a confirmed/locked SO — instead of forcing delete + recreate.
  bool get _canEditParty => !_hasDo;
  // Human-readable DO reference(s) for cascade-lock messages.
  String get _doMsg => _doRefs.isEmpty
      ? 'a Delivery Order exists against this SO. Delete it first.'
      : 'Delivery Order ${_doRefs.join(', ')} exists against this SO. Delete it first.';
  bool get _canDelete {
    if (_isLocked) return false; // locked/delivered SOs cannot be deleted
    return _isAdmin; // permanent delete is admin-only; everyone else uses Cancel
  }

  Future<void> _deleteSO() async {
    // Cascade check: no DO should exist for this SO
    try {
      final dos = await Supabase.instance.client.from('delivery_orders').select('id, voucher_number, is_voided').eq('so_id', _detail['id']);
      final active = (dos as List).where((d) => d['is_voided'] != true).toList();
      if (active.isNotEmpty) {
        final refs = [for (final d in active) (d['voucher_number'] as String? ?? '').trim()].where((s) => s.isNotEmpty).toList();
        _showSnack(refs.isEmpty
            ? 'Cannot delete: ${active.length} Delivery Order(s) exist. Delete them first.'
            : 'Cannot delete: Delivery Order ${refs.join(', ')} exists. Delete it first.');
        return;
      }
    } catch (e) { _showSnack(friendlyError('Could not check', e)); return; }

    final confirm = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Delete Sales Order?'),
      content: Text('Permanently delete ${(_detail['voucher_number'] as String? ?? '').isEmpty ? 'this cancelled order' : _detail['voucher_number']}? This cannot be undone.'),
      actions: [
        TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger),
            onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Delete')),
      ],
    ));
    if (confirm != true) return;

    try {
      // Bank voucher number for reuse — surface any failure so it's visible.
      final vNum = _detail['voucher_number'] as String? ?? '';
      final bankErr = await _bankCancelledVoucherNumber(
        orgId: _orgId,
        branchId: _detail['branch_id'] as String?,
        voucherNumber: vNum,
      );
      if (bankErr != null) _showSnack('Bank # failed: $bankErr');
      await _logAudit(_detail['id'] as String, 'SO', 'deleted', 'Voucher $vNum deleted by admin');
      try { await Supabase.instance.client.from('scheme_redemptions').delete().eq('voucher_type', 'SO').eq('voucher_id', _detail['id']); } catch (_) {}
      // Any DO still on this SO is voided (active ones were blocked above). A voided
      // DO is a dead delivery but its row still holds the so_id FK, so remove it (and
      // its items / any Sales Invoice raised from it) to free the SO for deletion.
      final doRows = await Supabase.instance.client.from('delivery_orders').select('id').eq('so_id', _detail['id']);
      final doIds = [for (final d in doRows as List) d['id'] as String];
      if (doIds.isNotEmpty) {
        final siRows = await Supabase.instance.client.from('sales_invoices').select('id').inFilter('do_id', doIds);
        final siIds = [for (final si in siRows as List) si['id'] as String];
        if (siIds.isNotEmpty) {
          await Supabase.instance.client.from('sales_invoice_items').delete().inFilter('invoice_id', siIds);
          await Supabase.instance.client.from('sales_invoices').delete().inFilter('id', siIds);
        }
        await Supabase.instance.client.from('delivery_order_items').delete().inFilter('delivery_order_id', doIds);
        await Supabase.instance.client.from('delivery_orders').delete().inFilter('id', doIds);
      }
      await Supabase.instance.client.from('sales_order_items').delete().eq('sales_order_id', _detail['id']);
      await Supabase.instance.client.from('sales_orders').delete().eq('id', _detail['id']);
      _showSnack('Deleted');
      setState(() { _selectedId = null; _detail = {}; _items = []; });
      await _loadList();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _printSO() async {
    final user = ref.read(currentUserProvider);
    VoucherLine soLine(Map it) => VoucherLine(
      product: it['products']?['name'] as String? ?? '-',
      sku: it['products']?['sku'] as String?,
      uom: it['uoms']?['abbreviation'] as String?,
      qty: (it['quantity'] as num?)?.toDouble() ?? 0,
      showPackSize: _pack.size,
      showPackQty: _pack.qty,
      packSize: _pack.packSizeOf(it['product_id']),
      packQty: _pack.packQtyOf(it['product_id'], it['quantity'] as num?),
      unitPrice: _showPrices && it['is_foc'] != true ? _rateOf(it) : null,
      lineTotal: _showPrices && it['is_foc'] != true ? _rateOf(it) * ((it['quantity'] as num?)?.toDouble() ?? 0) : null,
    );
    final lines = _items.where((it) => it['is_foc'] != true).map(soLine).toList();
    final orderValue = lines.fold<double>(0, (a, l) => a + (l.lineTotal ?? 0));
    final focLines = _items.where((it) => it['is_foc'] == true).map(soLine).toList();
    final date = _detail['voucher_date'] != null
        ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : null;
    final cust = _detail['customers'] as Map?;
    final createdAt = _detail['created_at'] != null
        ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(_detail['created_at'] as String).toLocal()) : null;
    await VoucherPdf.printVoucher(
      watermark: VoucherPdf.docMark(_detail),
      voucherNumber: _detail['voucher_number'] as String? ?? '-',
      voucherTypeLabel: 'Sales Order',
      orgName: user?.orgName ?? 'Opstation',
      branchName: _detail['branches']?['name'] as String?,
      date: date,
      customerOrSupplier: cust?['shop_name'] as String? ?? 'Walk-in',
      customerCode: cust?['code'] as String?,
      customerAddress: cust?['address'] as String?,
      customerContact: cust?['contact_person'] as String?,
      customerPhone: cust?['phone'] as String?,
      salespersonName: _meta.salespersonName,
      status: (_detail['status'] as String? ?? '').replaceAll('_', ' '),
      remarks: _detail['remarks'] as String?,
      lines: lines,
      focLines: focLines.isEmpty ? null : focLines,
      grandTotal: _showPrices ? orderValue : null,
      preparedBy: _meta.preparedBy,
      createdAt: createdAt,
      footerNote: _meta.soFooter,
    );
  }

  /// voucher id -> has it been saved (confirmed) at least once? Until then it is a draft being typed and its
  /// line edits are not put in the trail (see voucher_audit_policy.dart).
  final Map<String, bool> _savedCache = {};

  Future<bool> _isSaved(String id) async {
    final cached = _savedCache[id];
    if (cached != null) return cached;
    final st = _detail['id'] == id ? _detail['status'] as String? : null;
    if (st != null && st != 'draft') return _savedCache[id] = true;
    try {
      final r = await Supabase.instance.client.from('voucher_audit_log').select('id')
          .eq('voucher_id', id).eq('action', 'confirmed').limit(1);
      return _savedCache[id] = (r as List).isNotEmpty;
    } catch (_) {
      return true; // cannot tell: record as before
    }
  }

  // Keystroke on an SO line's qty: update the line (and the total) at once, save shortly after.
  void _soLiveQty(String itemId, String text) {
    final q = double.tryParse(text.trim());
    if (q == null || q <= 0) return;
    final idx = _items.indexWhere((i) => i['id'] == itemId);
    if (idx < 0) return;
    _soPersistedQty.putIfAbsent(itemId, () => (_items[idx]['quantity'] as num?)?.toDouble() ?? 0);
    setState(() => _items[idx]['quantity'] = q);
    _soQtyTimers[itemId]?.cancel();
    _soQtyTimers[itemId] = Timer(const Duration(milliseconds: 700), () {
      if (mounted) _soSaveQty(itemId, reload: false);
    });
  }

  Future<void> _soSaveQty(String itemId, {required bool reload}) async {
    _soQtyTimers.remove(itemId)?.cancel();
    final idx = _items.indexWhere((i) => i['id'] == itemId);
    if (idx < 0) return;
    final c = _qtyControllers[itemId];
    final newQty = double.tryParse(c?.text.trim() ?? '');
    final saved = _soPersistedQty[itemId] ?? (_items[idx]['quantity'] as num?)?.toDouble() ?? 0;
    if (newQty == null || newQty <= 0) {
      // Not a usable qty: put the box and the total back to what is saved.
      c?.text = _plain4(saved);
      if (mounted) setState(() => _items[idx]['quantity'] = saved);
      return;
    }
    if (newQty == saved) {
      _soPersistedQty.remove(itemId);
      if (reload && _detail['id'] != null) _loadDetail(_detail['id'] as String);
      return;
    }
    if (_soQtySaving.contains(itemId)) { _soQtyRerun.add(itemId); return; }
    _soQtySaving.add(itemId);
    try {
      await Supabase.instance.client.from('sales_order_items').update({'quantity': newQty}).eq('id', itemId);
      _soPersistedQty[itemId] = newQty;
      await _logAudit(_detail['id'] as String, 'SO', 'line_edited',
          '${_items[idx]['products']?['name'] ?? 'Line'}: qty ${_n4(saved)} → ${_n4(newQty)}');
      if (reload && mounted) _loadDetail(_detail['id'] as String);
    } catch (e) {
      // Not saved: put the line (and the total) back to what is saved.
      c?.text = _plain4(saved);
      if (mounted) setState(() => _items[idx]['quantity'] = saved);
      _showSnack(friendlyError('That did not save', e));
    } finally {
      _soQtySaving.remove(itemId);
      if (_soQtyRerun.remove(itemId) && mounted) { _soSaveQty(itemId, reload: reload); }
    }
  }

  Future<void> _logAudit(String voucherId, String type, String action, String? details) async {
    if (isDraftNoise(action) && !(await _isSaved(voucherId))) return;
    await _writeAudit(voucherId, type, action, details);
  }

  Future<void> _writeAudit(String voucherId, String type, String action, String? details, {DateTime? at, String? by}) async {
    final orgId = _orgId; final userId = by ?? ref.read(currentUserProvider)?.id;
    if (orgId == null) return;
    try {
      await Supabase.instance.client.from('voucher_audit_log').insert({
        'org_id': orgId, 'voucher_type': type, 'voucher_id': voucherId,
        'action': action, 'details': details, 'performed_by': userId,
        if (at != null) 'performed_at': at.toUtc().toIso8601String(),
      });
    } catch (_) {}
  }

  Future<void> _createNew() async {
    final orgId = _orgId; final branchId = _branchId;
    if (orgId == null || branchId == null) { _showSnack('Select a branch first'); return; }
    final year = DateTime.now().year;
    try {
      final voucherNum = await VoucherPrefix.apply(orgId, await Supabase.instance.client.rpc('next_voucher_number', params: {'p_org_id': orgId, 'p_branch_id': branchId, 'p_type': 'SO', 'p_year': year}), type: 'SO', year: year);
      final id = 'so_${DateTime.now().millisecondsSinceEpoch}';
      await Supabase.instance.client.from('sales_orders').insert({
        'id': id, 'org_id': orgId, 'branch_id': branchId,
        'voucher_number': voucherNum,
        'voucher_date': DateFormat('yyyy-MM-dd').format(DateTime.now()),
        'status': 'draft', 'is_locked': false,
        'created_by': ref.read(currentUserProvider)?.id,
      });
      await _logAudit(id, 'SO', 'created', 'Sales Order created');
      _showSnack('SO created');
      await _loadList();
      _loadDetail(id);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  /// Remarks autosave: the order itself, plus its Delivery Orders and Invoices that are not locked yet.
  Future<void> _saveSoRemarks(String? text) async {
    final id = _detail['id'] as String?;
    if (id == null) return;
    final db = Supabase.instance.client;
    await db.from('sales_orders').update({'remarks': text, 'updated_at': DateTime.now().toUtc().toIso8601String()}).eq('id', id);
    _detail['remarks'] = text;
    try { await db.from('delivery_orders').update({'remarks': text}).eq('so_id', id).eq('is_locked', false); } catch (_) {}
    try { await db.from('sales_invoices').update({'remarks': text}).eq('so_id', id).eq('is_locked', false); } catch (_) {}
  }

  /// Pack sizes and profile prices are read when the order opens; products added afterwards need them too.
  Future<void> _refreshItemInfo() async {
    try {
      final oid = _orgId; if (oid == null) return;
      final pids = [for (final it in _items) it['product_id']];
      final pack = await PackInfo.load(orgId: oid, branchId: _detail['branch_id'] as String?, cfgKey: 'org.so_print_cols', productIds: pids);
      final prices = <String, double>{};
      if (_showPrices && pids.isNotEmpty) {
        final pr = await Supabase.instance.client.from('products').select('id, selling_price').inFilter('id', [for (final x in pids) '$x']);
        for (final r in pr as List) { prices['${r['id']}'] = (r['selling_price'] as num?)?.toDouble() ?? 0; }
      }
      if (mounted) setState(() { _pack = pack; if (_showPrices) _prices = prices; });
    } catch (_) {}
  }

  num? _soLiveQtyOf(Map item) => double.tryParse(_qtyControllers[item['id']]?.text.trim() ?? '') ?? (item['quantity'] as num?);

  Future<bool> _addItem() async {
    if (!_canEditLines) { _showSnack('Cannot add: $_doMsg'); return false; }
    if (_addProductId == null || _addUomId == null) { _showSnack('Select product and UOM'); return false; }
    final qty = double.tryParse(_addQtyCtrl.text.trim()) ?? 0;
    if (qty <= 0) { _showSnack('Enter valid qty'); return false; }
    if (_items.any((i) => i['product_id'] == _addProductId && i['is_foc'] != true)) {
      _showSnack('Product already added — edit its quantity instead');
      return false;
    }
    final itemId = 'soi_${DateTime.now().millisecondsSinceEpoch}';
    final prod = _products.firstWhere((p) => p['id'] == _addProductId, orElse: () => {});
    final uom = _uoms.firstWhere((u) => u['id'] == _addUomId, orElse: () => {});
    try {
      // Instant-incentive customer: the line is tagged when the order is made, so history stays fixed.
      final instant = await isInstantIncentiveCustomer(_detail['customer_id'] as String?);
      await Supabase.instance.client.from('sales_order_items').insert({
        'id': itemId,
        'sales_order_id': _detail['id'],
        'product_id': _addProductId, 'uom_id': _addUomId,
        'quantity': qty, 'unit_price': 0, 'discount': 0, 'qty_delivered': 0,
        if (instant) ...{'scheme_name': kInstantIncentiveLabel, 'incentive_excluded': true},
      });
      await _logAudit(_detail['id'] as String, 'SO', 'line_added',
          'Added ${prod['name'] ?? 'item'} × ${_plain4(qty)} ${uom['abbreviation'] ?? ''}'.trim());
      _qtyControllers[itemId] = TextEditingController(text: _plain4(qty));
      setState(() {
        _items.add({
          'id': itemId,
          'sales_order_id': _detail['id'],
          'product_id': _addProductId,
          'uom_id': _addUomId,
          'quantity': qty,
          'products': {'name': prod['name'], 'sku': prod['sku']},
          'uoms': {'name': uom['name'], 'abbreviation': uom['abbreviation']},
        });
        _addProductId = null; _addUomId = null; _addQtyCtrl.text = '1';
      });
      _refreshItemInfo();
      return true;
    } catch (e) { _showSnack(friendlyError('That did not save', e)); return false; }
  }

  // Open the product picker (keyboard nav), set product + default UOM, then
  // focus the Qty field. Shared by the "+ Add product" tap and the Enter loop.
  Future<bool> _pickAddProduct() async {
    if (!_canEditLines) { _showSnack('Cannot add: $_doMsg'); return false; }
    final p = await pickProduct(context, _visibleProducts, title: 'Add product');
    if (p == null || p.isEmpty) return false; // × / Esc ends the loop
    setState(() {
      _addProductId = p['id'] as String?;
      _addUomId = p['base_uom_id'] as String?;   // default UOM
      _addQtyCtrl.text = '1';
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _addQtyCtrl.selection = TextSelection(baseOffset: 0, extentOffset: _addQtyCtrl.text.length);
      _addQtyFocus.requestFocus();
    });
    return true;
  }

  // Enter on Qty: add the line, then immediately reopen the picker for the next
  // product. Loop ends when the picker is dismissed (× / Esc).
  Future<void> _addItemAndPickNext() async {
    final ok = await _addItem();
    if (!ok) return;
    // small delay so the list rebuild settles before reopening the modal
    await Future.delayed(const Duration(milliseconds: 50));
    // ignore: use_build_context_synchronously
    if (!mounted) return;
    final more = await _pickAddProduct();
    if (!more) return; // dismissed → loop ends
  }

  // Shows which schemes have been applied to this order (name + description).
  Widget _appliedSchemesBanner() => SchemesBanner(
      title: 'Schemes applied',
      rows: _appliedSchemes,
      onRemove: _canEditLines ? _removeScheme : null);

  // Free-of-Cost items section: same shape as the paid items table, but lines
  // carry no price (zero invoice value) and are consumed at cost downstream.
  Widget _buildFocSection() {
    final focItems = _items.where((it) => it['is_foc'] == true).toList();
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.teal.withOpacity(0.45)),
      ),
      child: Column(children: [
        // Header
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            color: Colors.teal.withOpacity(0.07),
            borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
          ),
          child: Row(children: [
            const Icon(Icons.card_giftcard, size: 16, color: Colors.teal),
            const SizedBox(width: 6),
            const Text('Free of Cost Items', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: Colors.teal)),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(color: Colors.teal.withOpacity(0.12), borderRadius: BorderRadius.circular(4)),
              child: const Text('No invoice value', style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: Colors.teal)),
            ),
          ]),
        ),
        const Divider(height: 1),
        // Column header
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          decoration: ErpLook.footRow(),
          child: Row(children: [
            Expanded(flex: 4, child: Text(ErpLook.cap('Product'), style: ErpLook.th())),
            Expanded(flex: 1, child: Text(ErpLook.cap('UOM'), style: ErpLook.th())),
            Expanded(flex: 2, child: Text(ErpLook.cap('Qty (free)'), style: ErpLook.th())),
            SizedBox(width: _canEditLines ? 40 : 0),
          ]),
        ),
        const Divider(height: 1),
        if (focItems.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Align(alignment: Alignment.centerLeft, child: Text('No free items added.', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
          ),
        ...focItems.map((item) {
          final qty = (item['quantity'] as num?)?.toDouble() ?? 0;
          return Column(children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: Row(children: [
                Expanded(flex: 4, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(item['products']?['name'] as String? ?? '', style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                  if (item['products']?['sku'] != null)
                    Text(item['products']['sku'] as String, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                ])),
                Expanded(flex: 1, child: Text(item['uoms']?['abbreviation'] as String? ?? '-', style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13))),
                Expanded(flex: 2, child: _canEditLines
                    ? SizedBox(height: 32, child: TextField(
                        controller: _qtyControllers[item['id'] as String],
                        decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6), border: OutlineInputBorder()),
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        onSubmitted: (v) async {
                          final newQty = double.tryParse(v) ?? qty;
                          await Supabase.instance.client.from('sales_order_items').update({'quantity': newQty}).eq('id', item['id']);
                          if (newQty != qty) {
                            await _logAudit(_detail['id'] as String, 'SO', 'line_edited',
                                '${item['products']?['name'] ?? 'Line'}: qty ${_n4(qty)} → ${_n4(newQty)}');
                          }
                          _loadDetail(_detail['id'] as String);
                        },
                      ))
                    : Text(_n4(qty), style: const TextStyle(fontWeight: FontWeight.w600))),
                if (_canEditLines) SizedBox(width: 40, child: IconButton(
                  icon: const Icon(Icons.delete_outline, size: 16, color: AppTheme.danger),
                  onPressed: () => _deleteItem(item['id'] as String),
                )),
              ]),
            ),
            const Divider(height: 1),
          ]);
        }),
        // Add row
        if (_canEditLines) Padding(
          padding: const EdgeInsets.all(12),
          child: Row(children: [
            Expanded(flex: 4, child: Builder(builder: (ctx) {
              final sel = _focProductId == null ? null : _products.firstWhere((x) => x['id'] == _focProductId, orElse: () => <String, dynamic>{});
              final name = (sel == null || sel.isEmpty) ? null : sel['name'] as String?;
              return InkWell(
                onTap: () => _pickFocProduct(),
                child: InputDecorator(
                  decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 10), border: OutlineInputBorder()),
                  child: Row(children: [
                    Expanded(child: Text(name ?? '+ Add free product', maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, color: name == null ? AppTheme.primary : Colors.black87))),
                    const Icon(Icons.arrow_drop_down, size: 20, color: AppTheme.textSecondary),
                  ]),
                ),
              );
            })),
            const SizedBox(width: 8),
            Expanded(flex: 1, child: DropdownButtonFormField<String>(
              value: _focUomId,
              decoration: const InputDecoration(hintText: 'UOM', isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6)),
              items: _uoms.map((u) => DropdownMenuItem(value: u['id'] as String, child: Text(u['abbreviation'] as String? ?? '', style: const TextStyle(fontSize: 13)))).toList(),
              onChanged: (v) => setState(() => _focUomId = v),
            )),
            const SizedBox(width: 8),
            Expanded(flex: 2, child: TextField(
              controller: _focQtyCtrl,
              focusNode: _focQtyFocus,
              decoration: const InputDecoration(hintText: 'Qty', isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6), border: OutlineInputBorder()),
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _addFocItemAndPickNext(),
            )),
            const SizedBox(width: 8),
            const Expanded(flex: 2, child: SizedBox.shrink()),
            SizedBox(width: 40, child: IconButton(
              icon: const Icon(Icons.add_circle, color: AppTheme.primary, size: 20),
              onPressed: _addFocItem,
              tooltip: 'Add free item',
            )),
          ]),
        ),
      ]),
    );
  }

  // Same flow as the paid items: pick, focus Qty, Enter adds and reopens the picker.
  Future<bool> _pickFocProduct() async {
    if (!_canEditLines) { _showSnack('Cannot add: $_doMsg'); return false; }
    final p = await pickProduct(context, _visibleProducts, title: 'Add free product');
    if (p == null || p.isEmpty) return false;
    setState(() {
      _focProductId = p['id'] as String?;
      _focUomId = p['base_uom_id'] as String?;
      _focQtyCtrl.text = '1';
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _focQtyCtrl.selection = TextSelection(baseOffset: 0, extentOffset: _focQtyCtrl.text.length);
      _focQtyFocus.requestFocus();
    });
    return true;
  }

  Future<void> _addFocItemAndPickNext() async {
    final before = _items.length;
    await _addFocItem();
    if (!mounted || _items.length <= before) return;
    await Future.delayed(const Duration(milliseconds: 50));
    if (!mounted) return;
    await _pickFocProduct();
  }

  Future<void> _addFocItem() async {
    if (!_canEditLines) { _showSnack('Cannot add: $_doMsg'); return; }
    if (_focProductId == null || _focUomId == null) { _showSnack('Select product and UOM'); return; }
    final qty = double.tryParse(_focQtyCtrl.text.trim()) ?? 0;
    if (qty <= 0) { _showSnack('Enter valid qty'); return; }
    if (_items.any((i) => i['product_id'] == _focProductId && i['is_foc'] == true)) {
      _showSnack('Product already added to FOC — edit its quantity instead');
      return;
    }
    final itemId = 'soi_${DateTime.now().millisecondsSinceEpoch}';
    final prod = _products.firstWhere((p) => p['id'] == _focProductId, orElse: () => {});
    final uom = _uoms.firstWhere((u) => u['id'] == _focUomId, orElse: () => {});
    try {
      await Supabase.instance.client.from('sales_order_items').insert({
        'id': itemId,
        'sales_order_id': _detail['id'],
        'product_id': _focProductId, 'uom_id': _focUomId,
        'quantity': qty, 'unit_price': 0, 'discount': 0, 'qty_delivered': 0,
        'is_foc': true,
      });
      await _logAudit(_detail['id'] as String, 'SO', 'line_added',
          'Added FOC ${prod['name'] ?? 'item'} × ${_plain4(qty)} ${uom['abbreviation'] ?? ''}'.trim());
      _qtyControllers[itemId] = TextEditingController(text: _plain4(qty));
      setState(() {
        _items.add({
          'id': itemId,
          'sales_order_id': _detail['id'],
          'product_id': _focProductId,
          'uom_id': _focUomId,
          'quantity': qty,
          'is_foc': true,
          'products': {'name': prod['name'], 'sku': prod['sku']},
          'uoms': {'name': uom['name'], 'abbreviation': uom['abbreviation']},
        });
        _focProductId = null; _focUomId = null; _focQtyCtrl.text = '1';
      });
      _refreshItemInfo();
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  // ── "Schemes available" hint ─────────────────────────────────────────────
  // After every change to the order, quietly ask the scheme engine whether a
  // scheme now applies that is not on the order yet. If so, the Schemes button
  // shows a count and pulses (once per new set of schemes, until it is opened).
  void _scheduleSchemeHint() {
    _schemeHintTimer?.cancel();
    _schemeHintTimer = Timer(const Duration(milliseconds: 700), _refreshSchemeHint);
  }

  void _setSchemeHint(int n, String sig) {
    if (!mounted) return;
    if (_schemeAvail == n && _schemeAvailSig == sig) return;
    setState(() { _schemeAvail = n; _schemeAvailSig = sig; });
  }

  Future<void> _refreshSchemeHint() async {
    final orgId = _orgId;
    final orderId = _detail['id'];
    if (!mounted || orgId == null || orderId == null || !_schemesEnabled || !_canEditLines) { _setSchemeHint(0, ''); return; }
    final custId = _detail['customer_id'] as String?;
    final branchId = _detail['branch_id'] as String? ?? _branchId;
    final lines = _items.where((it) => it['is_foc'] != true).map((it) => {
          'product_id': it['product_id'],
          'qty': (it['quantity'] as num?)?.toDouble() ?? 0,
          'unit_price': 0,
        }).toList();
    if (lines.isEmpty) { _setSchemeHint(0, ''); return; }
    try {
      final client = Supabase.instance.client;
      final res = await client.rpc('scheme_suggest', params: {
        'p_org': orgId, 'p_branch': branchId, 'p_customer': custId, 'p_lines': lines,
      });
      final applied = {for (final r in _appliedSchemes) '${r['scheme_id']}'};
      final foc = List<Map<String, dynamic>>.from((res as List?) ?? const [])
          .where((s) => (s['type'] == 'foc' || s['type'] == 'combo') && !applied.contains('${s['scheme_id']}'))
          .toList();
      Map<String, dynamic>? elig;
      if (custId != null && foc.any((s) => (s['block_aging_days'] != null) || s['block_over_limit'] == true)) {
        try {
          final e = await client.rpc('scheme_customer_eligibility', params: {'p_org': orgId, 'p_customer': custId});
          elig = e is Map ? Map<String, dynamic>.from(e) : null;
        } catch (_) {}
      }
      final user = ref.read(currentUserProvider);
      // Count only schemes this user could actually apply (not hard-blocked).
      final usable = foc.where((s) => schemeBlockReasons(s, elig).isEmpty || canOverrideScheme(s, user)).toList();
      if (!mounted || _detail['id'] != orderId) return; // moved to another order meanwhile
      final ids = [for (final s in usable) '${s['scheme_id']}']..sort();
      _setSchemeHint(usable.length, ids.join(','));
    } catch (_) {/* only a hint: never disturb the order */}
  }

  // ── Schemes: detect eligible FOC schemes for the current lines and, on
  // confirm, add the free goods as FOC lines. Slab-discount schemes execute on
  // the Sales Invoice (where prices are set), not here.
  Future<void> _checkSchemes() async {
    if (_schemeBusy) return;
    final orgId = _orgId; if (orgId == null) return;
    final custId = _detail['customer_id'] as String?;
    final branchId = _detail['branch_id'] as String? ?? _branchId;
    final lines = _items.where((it) => it['is_foc'] != true).map((it) => {
          'product_id': it['product_id'],
          'qty': (it['quantity'] as num?)?.toDouble() ?? 0,
          'unit_price': 0,
        }).toList();
    setState(() => _schemeBusy = true);
    try {
      final client = Supabase.instance.client;
      final res = await client.rpc('scheme_suggest', params: {
        'p_org': orgId, 'p_branch': branchId, 'p_customer': custId, 'p_lines': lines,
      });
      final all = List<Map<String, dynamic>>.from((res as List?) ?? const []);
      final foc = all.where((s) => s['type'] == 'foc' || s['type'] == 'combo').toList();
      Map<String, dynamic>? elig;
      if (custId != null && foc.any((s) => (s['block_aging_days'] != null) || s['block_over_limit'] == true)) {
        try {
          final e = await client.rpc('scheme_customer_eligibility', params: {'p_org': orgId, 'p_customer': custId});
          elig = e is Map ? Map<String, dynamic>.from(e) : null;
        } catch (_) {}
      }
      if (!mounted) return;
      setState(() => _schemeBusy = false);
      if (foc.isEmpty) { _showSnack('No schemes currently apply to this order'); return; }
      setState(() => _schemeSeenSig = _schemeAvailSig); // they have looked: stop pulsing
      final chosen = await showSchemeSelectionDialog(
        context: context,
        schemes: foc,
        eligibility: elig,
        user: ref.read(currentUserProvider),
        note: 'Free goods are added as FOC lines on the order; a non-inventory reward is recorded on the voucher.',
        benefitLabel: (s) {
          final items = List<Map<String, dynamic>>.from(s['free_items'] as List? ?? const []);
          final parts = items.map((fi) {
            final fp = fi['free_product_id'] as String?;
            final name = _products.firstWhere((p) => p['id'] == fp, orElse: () => const {})['name'] ?? 'product';
            return '${_plain4((fi['free_qty'] as num?)?.toDouble())} × $name';
          }).toList();
          final ft = (s['free_text'] as String?)?.trim() ?? '';
          if (ft.isNotEmpty) parts.add('$ft (non-inventory)');
          return 'Free: ${parts.join(', ')}';
        },
      );
      if (chosen == null || chosen.isEmpty) return;
      await _applyFocSchemes(chosen, custId, branchId);
    } catch (e) {
      if (mounted) setState(() => _schemeBusy = false);
      _showSnack(friendlyError('Could not check schemes', e));
    }
  }

  Future<void> _applyFocSchemes(List<Map<String, dynamic>> schemes, String? custId, String? branchId) async {
    final orgId = _orgId; if (orgId == null) return;
    setState(() => _schemeBusy = true);
    final client = Supabase.instance.client;
    final user = ref.read(currentUserProvider);
    int applied = 0;
    try {
      for (final s in schemes) {
        final items = List<Map<String, dynamic>>.from(s['free_items'] as List? ?? const []);
        double totalFree = 0;
        for (final fi in items) {
          final freeProd = fi['free_product_id'] as String?;
          final freeQty = (fi['free_qty'] as num?)?.toDouble() ?? 0;
          if (freeProd == null || freeQty <= 0) continue;
          final prod = _products.firstWhere((p) => p['id'] == freeProd, orElse: () => const {});
          final uomId = prod['base_uom_id'] as String?;
          if (uomId == null) continue;
          // Idempotent: update an existing FOC line for this product, else add.
          final existing = _items.firstWhere((it) => it['is_foc'] == true && it['product_id'] == freeProd, orElse: () => const {});
          if (existing.isNotEmpty) {
            await client.from('sales_order_items').update({'quantity': freeQty}).eq('id', existing['id']);
          } else {
            final itemId = 'soi_${DateTime.now().microsecondsSinceEpoch}';
            await client.from('sales_order_items').insert({
              'id': itemId,
              'sales_order_id': _detail['id'],
              'product_id': freeProd, 'uom_id': uomId,
              'quantity': freeQty, 'unit_price': 0, 'discount': 0, 'qty_delivered': 0,
              'is_foc': true,
            });
          }
          totalFree += freeQty;
        }
        // Log the redemption.
        // One log row per scheme per order: applying again updates it instead of
        // adding a second one (which used to be counted twice in the report).
        await client.from('scheme_redemptions').upsert({
          'id': 'rdm_${_detail['id']}_${s['scheme_id']}',
          'org_id': orgId,
          'scheme_id': s['scheme_id'],
          'scheme_name': s['name'],
          'scheme_type': s['type'] ?? 'foc',
          'voucher_type': 'SO',
          'voucher_id': _detail['id'],
          'voucher_number': _detail['voucher_number'],
          'customer_id': custId,
          'branch_id': branchId,
          'benefit_type': 'foc',
          'free_qty': totalFree,
          'applied_by': user?.id,
          'applied_by_name': user?.name,
          'meta': {'free_items': items, 'description': s['description'], 'free_text': s['free_text']},
        }, onConflict: 'org_id,voucher_type,voucher_id,scheme_id');
        try {
          // Dealer incentive: lines this scheme touched are not counted when the scheme says so.
          final scope = await loadSchemeScope('${s['scheme_id']}');
          if (scope.excl) {
            final type = '${s['type'] ?? 'foc'}';
            final ids = <String>[
              for (final it in _items)
                if (it['is_foc'] != true && scope.qualifiesFoc(type, it['product_id'] as String?, (it['quantity'] as num?)?.toDouble() ?? 0)) it['id'] as String
            ];
            await tagSchemeLines('sales_order_items', ids, '${s['scheme_id']}', '${s['name']}');
            await tagSchemeFocLines('sales_order_items', 'sales_order_id', '${_detail['id']}',
                [for (final fi in items) if (fi['free_product_id'] is String) fi['free_product_id'] as String], '${s['scheme_id']}', '${s['name']}');
          }
        } catch (_) {}
        try {
          await _logAudit(_detail['id'] as String, 'SO', 'scheme_applied',
              'Applied "${s['name']}"${totalFree > 0 ? ' — free goods ${_plain4(totalFree)}' : ''}');
        } catch (_) {}
        applied++;
      }
      await _loadDetail(_detail['id'] as String);
      if (mounted) showSchemeSuccess(context, applied == 1 ? 'Scheme applied — free goods added' : '$applied schemes applied');
    } catch (e) {
      _showSnack(friendlyError('Could not apply the scheme', e));
    } finally {
      if (mounted) setState(() => _schemeBusy = false);
    }
  }

  /// Take an applied scheme off this order: removes its free-goods lines and its
  /// log row. Only while the order's lines can still be edited (no DO yet).
  Future<void> _removeScheme(Map<String, dynamic> r) async {
    if (!_canEditLines) { _showSnack('Cannot remove: $_doMsg'); return; }
    final name = r['scheme_name'] as String? ?? 'this scheme';
    Set<String> freeIdsOf(Map<String, dynamic> x) => {
          for (final fi in (((x['meta'] as Map?)?['free_items']) as List? ?? const []))
            if (fi is Map && fi['free_product_id'] is String) fi['free_product_id'] as String
        };
    final keep = <String>{for (final o in _appliedSchemes) if (o['id'] != r['id']) ...freeIdsOf(o)};
    final freeIds = freeIdsOf(r).difference(keep); // a free product another scheme still gives stays
    final ok = await showDialog<bool>(context: context, builder: (dctx) => AlertDialog(
      title: const Text('Remove scheme?'),
      content: Text('Remove "$name" from ${_detail['voucher_number']}? Its free goods will be taken off the order.'),
      actions: [
        TextButton(onPressed: () => Navigator.of(dctx).pop(false), child: const Text('Cancel')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger),
            onPressed: () => Navigator.of(dctx).pop(true), child: const Text('Remove')),
      ],
    ));
    if (ok != true) return;
    try {
      final client = Supabase.instance.client;
      if (freeIds.isNotEmpty) {
        await client.from('sales_order_items').delete()
            .eq('sales_order_id', _detail['id']).eq('is_foc', true).inFilter('product_id', freeIds.toList());
      }
      await client.from('scheme_redemptions').delete().eq('id', r['id']);
      await clearSchemeTags('sales_order_items', 'sales_order_id', '${_detail['id']}', '${r['scheme_id']}');
      try { await _logAudit(_detail['id'] as String, 'SO', 'scheme_removed', 'Removed "$name"${freeIds.isEmpty ? '' : ' and its free goods'}'); } catch (_) {}
      await _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('Could not remove the scheme', e)); }
  }

  Future<void> _deleteItem(String itemId) async {
    if (!_canEditLines) { _showSnack('Cannot remove: $_doMsg'); return; }
    try {
      final gone = _items.firstWhere((i) => i['id'] == itemId, orElse: () => <String, dynamic>{});
      await Supabase.instance.client.from('sales_order_items').delete().eq('id', itemId);
      setState(() {
        _items.removeWhere((i) => i['id'] == itemId);
        _qtyControllers.remove(itemId)?.dispose();
      });
      await _logAudit(_detail['id'] as String, 'SO', 'line_removed',
          'Removed ${gone['products']?['name'] ?? 'item'}${gone['quantity'] == null ? '' : ' (qty ${_n4(gone['quantity'] as num)})'}');
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  /// Admin toggle org.so_save_prompt: a message with two buttons before the order is saved.
  /// The first button carries on and saves; the second returns to the order.
  Future<bool> _confirmSavePrompt() async {
    final orgId = _orgId;
    if (orgId == null) return true;
    String msg = '', yes = '', no = '';
    try {
      final rows = await Supabase.instance.client.from('app_config').select('key,value,branch_id')
          .eq('org_id', orgId)
          .inFilter('key', ['org.so_save_prompt', 'org.so_save_prompt_text', 'org.so_save_prompt_yes', 'org.so_save_prompt_no']);
      final m = <String, String>{};
      for (final r in rows as List) {
        final b = r['branch_id'];
        if (b == null || '$b'.isEmpty) m['${r['key']}'] = '${r['value'] ?? ''}'.trim();
      }
      if (m['org.so_save_prompt'] != 'true') return true;
      msg = m['org.so_save_prompt_text'] ?? '';
      yes = m['org.so_save_prompt_yes'] ?? '';
      no = m['org.so_save_prompt_no'] ?? '';
    } catch (_) { return true; } // never block saving because the setting could not be read
    final ok = await showDialog<bool>(context: context, barrierDismissible: false, builder: (ctx) => AlertDialog(
      content: SizedBox(width: 380, child: Text(msg.isEmpty ? 'Please check the order before saving.' : msg, style: const TextStyle(fontSize: 14))),
      actions: [
        TextButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(false), child: Text(no.isEmpty ? 'Go back' : no)),
        ElevatedButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(true), child: Text(yes.isEmpty ? 'Proceed' : yes)),
      ],
    ));
    return ok == true;
  }

  Future<void> _confirmOrder() async {
    if (_items.isEmpty) { _showSnack('Add items first'); return; }
    // A confirmed SO flows SO → DO → SI, and the SI posts to AR against
    // customer_id as party_id. A null customer here would produce an invoice
    // with no party to receive against — uncollectable, un-ageable, invisible
    // on any ledger. Drafting without a customer stays allowed; confirming does
    // not. This guards every path into an SO, not just quotation conversion.
    final custId = _detail['customer_id'] as String?;
    if (custId == null || custId.isEmpty) {
      _showSnack('Select a customer before confirming');
      return;
    }
    if (!await _confirmSavePrompt()) return;
    SavingOverlay.show(context, label: 'Confirming…');
    try {
      await Supabase.instance.client.from('sales_orders').update({
        'status': 'confirmed', 'is_locked': true,
        'locked_at': DateTime.now().toUtc().toIso8601String(),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      final soId = _detail['id'] as String;
      if (!await _isSaved(soId)) {
        // The first save: the trail starts here. The draft's creation is recorded now, at the time it was
        // really created, then the confirmation.
        await _writeAudit(soId, 'SO', 'created', 'Sales Order created',
            at: DateTime.tryParse('${_detail['created_at'] ?? ''}'), by: _detail['created_by'] as String?);
        _savedCache[soId] = true;
      }
      await _logAudit(soId, 'SO', 'confirmed', '${_items.length} items confirmed');
      _showSnack('Order confirmed');
      await _loadList();
      await _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
    finally { SavingOverlay.hide(); }
  }

  Future<void> _toggleLock() async {
    if (!_isLocked && _items.isEmpty) { _showSnack('This voucher has no products. Add at least one product first.'); return; }
    final newLocked = !_isLocked;
    try {
      await Supabase.instance.client.from('sales_orders').update({
        'is_locked': newLocked,
        'locked_by': newLocked ? ref.read(currentUserProvider)?.id : null,
        'locked_at': newLocked ? DateTime.now().toUtc().toIso8601String() : null,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'SO', newLocked ? 'locked' : 'unlocked', null);
      _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _cancelOrder() async {
    final confirm = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Cancel Order'),
      content: const Text('Are you sure?'),
      actions: [
        TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('No')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger),
            onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Cancel')),
      ],
    ));
    if (confirm != true) return;
    try {
      // Bank the cancelled voucher number for reuse — surface failures.
      final vNum = _detail['voucher_number'] as String? ?? '';
      final bankErr = await _bankCancelledVoucherNumber(
        orgId: _orgId,
        branchId: _detail['branch_id'] as String?,
        voucherNumber: vNum,
      );
      if (bankErr != null) _showSnack('Bank # failed: $bankErr');
      await Supabase.instance.client.from('sales_orders').update({'status': 'cancelled'}).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'SO', 'cancelled', 'Voucher number $vNum freed for reuse');
      _showSnack('Cancelled');
      await _loadList();
      _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  // ── Short close ────────────────────────────────────────────────────────────
  // The customer will not take the rest of the order. Unlike Cancel (nothing delivered yet), this closes
  // an order that is partly delivered: the undelivered quantity is dropped and the order shows as delivered.
  // It happens at once, and lands in the admin's "Flagged for review" list. No stock or accounting effect.
  double get _undeliveredQty {
    var t = 0.0;
    for (final it in _items) {
      final q = (it['quantity'] as num?)?.toDouble() ?? 0;
      final d = (it['qty_delivered'] as num?)?.toDouble() ?? 0;
      if (q > d) t += q - d;
    }
    return t;
  }

  bool get _canShortClose =>
      _detail['short_closed_at'] == null && _detail['status'] == 'partially_delivered' && _undeliveredQty > 0;

  String _qtyTxt(double q) => q % 1 == 0 ? q.toStringAsFixed(0) : q.toStringAsFixed(2);

  Future<void> _shortCloseSo() async {
    final out = _undeliveredQty;
    if (out <= 0) { _showSnack('Nothing left to deliver on this order.'); return; }
    final reasonCtrl = TextEditingController();
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Close the remaining quantity?'),
      content: SizedBox(width: 380, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('${_qtyTxt(out)} unit(s) not yet delivered will be dropped and ${_detail['voucher_number']} will show as delivered. '
            'Stock and accounts are not affected. An admin will see this order in the review list.'),
        const SizedBox(height: 12),
        TextField(controller: reasonCtrl, minLines: 1, maxLines: 3,
            decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), labelText: 'Reason (optional)')),
      ])),
      actions: [
        TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: Colors.orange.shade800),
            onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Close remaining')),
      ],
    ));
    final reason = reasonCtrl.text.trim();
    reasonCtrl.dispose();
    if (ok != true) return;
    try {
      final now = DateTime.now().toUtc().toIso8601String();
      await Supabase.instance.client.from('sales_orders').update({
        'status': 'delivered',
        'short_closed_at': now,
        'short_closed_by': ref.read(currentUserProvider)?.id,
        'short_close_reason': reason.isEmpty ? null : reason,
        'short_close_reviewed_at': null, 'short_close_reviewed_by': null,
        'updated_at': now,
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'SO', 'short_closed',
          'Short-closed: ${_qtyTxt(out)} undelivered unit(s) dropped${reason.isEmpty ? '' : ' -- $reason'}');
      _showSnack('Order closed. The remaining quantity is dropped and flagged for admin review.');
      ref.invalidate(soShortCloseReviewPendingProvider);
      await _loadList();
      _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _markShortCloseReviewed() async {
    try {
      await Supabase.instance.client.from('sales_orders').update({
        'short_close_reviewed_at': DateTime.now().toUtc().toIso8601String(),
        'short_close_reviewed_by': ref.read(currentUserProvider)?.id,
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'SO', 'short_close_reviewed', 'Short close reviewed by admin');
      ref.invalidate(soShortCloseReviewPendingProvider);
      await _loadList();
      _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Widget _shortCloseBanner() {
    final reviewed = _detail['short_close_reviewed_at'] != null;
    final reason = ((_detail['short_close_reason'] as String?) ?? '').trim();
    String when = '';
    try { when = DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(_detail['short_closed_at'] as String).toLocal()); } catch (_) {}
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: const Color(0xFFFFF7ED), borderRadius: BorderRadius.circular(8), border: Border.all(color: const Color(0xFFFDBA74))),
      child: Row(children: [
        Icon(reviewed ? Icons.check_circle_outline : Icons.flag_outlined, size: 18, color: reviewed ? AppTheme.success : Colors.orange.shade800),
        const SizedBox(width: 8),
        Expanded(child: Text(
          'Short closed on $when${reason.isEmpty ? '' : ' -- $reason'}. ${reviewed ? 'Reviewed by admin.' : 'Waiting for admin review.'}',
          style: const TextStyle(fontSize: 12.5))),
        if (!reviewed && _isAdmin) TextButton(onPressed: _markShortCloseReviewed, child: const Text('Mark reviewed')),
      ]),
    );
  }

  List<Map<String, dynamic>> get _filteredOrders {
    return _orders.where((o) {
      final matchStatus = _statusFilter == 'all' || (_statusFilter == 'review' ? _soNeedsReview(o) : o['status'] == _statusFilter);
      final matchSearch = matchesQuery('${o['voucher_number'] ?? ''} ${o['customers']?['shop_name'] ?? ''}', _search);
      return matchStatus && matchSearch;
    }).toList();
  }

  Color _statusColor(String s) {
    switch (s) {
      case 'confirmed': return Colors.blue;
      case 'partially_delivered': return Colors.orange;
      case 'delivered': return AppTheme.success;
      case 'cancelled': return AppTheme.danger;
      default: return AppTheme.textSecondary;
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(erpModernLookProvider); // rebuild when the Classic / Modern look is switched
    return ErpLookScope(child: _buildScreen(context));
  }

  Widget _buildScreen(BuildContext context) {
    ref.listen<Map<String, dynamic>?>(selectedBranchProvider, (prev, next) {
      if (prev?['id'] != next?['id']) {
        setState(() { _selectedId = null; _detail = {}; _items = []; _listLoading = true; });
        _loadList();
      }
    });
    return CollapsibleListPane(
        detailActive: _selectedId != null,
        onBack: () => setState(() { _selectedId = null; }),
        listChild: Column(children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(children: [
                Row(children: [
                  const Text('Sales Orders', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                  const Spacer(),
                  const ErpLookGear(),
                  IconButton(icon: const Icon(Icons.add_circle, color: AppTheme.primary, size: 24), onPressed: _createNew, tooltip: 'New SO'),
                ]),
                const SizedBox(height: 8),
                TextField(
                  decoration: const InputDecoration(hintText: 'Search voucher or customer...', prefixIcon: Icon(Icons.search, size: 16), isDense: true, contentPadding: EdgeInsets.symmetric(vertical: 8)),
                  onChanged: (v) {
                    setState(() => _search = v);
                    _searchDebounce?.cancel();
                    _searchDebounce = Timer(const Duration(milliseconds: 350), () { if (mounted) _loadList(); });
                  },
                ),
                const SizedBox(height: 8),
                if (ErpLook.modern)
                Align(
                  alignment: Alignment.centerLeft,
                  child: Wrap(spacing: 6, runSpacing: 6, children: [
                    for (final f in [['all', 'All'], ['draft', 'Draft'], ['confirmed', 'Confirmed'], ['partially_delivered', 'Partial'], ['delivered', 'Delivered'], ['cancelled', 'Cancelled'], if (_isAdmin) ['review', 'Flagged for review']])
                      _soFilterChip(f[0], f[1]),
                  ]),
                )
                else
                SizedBox(width: double.infinity, child: DropdownButtonFormField<String>(
                  value: _statusFilter,
                  decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6)),
                  items: [
                    DropdownMenuItem(value: 'all', child: Text('All Status', style: TextStyle(fontSize: 12))),
                    DropdownMenuItem(value: 'draft', child: Text('Draft', style: TextStyle(fontSize: 12))),
                    DropdownMenuItem(value: 'confirmed', child: Text('Confirmed', style: TextStyle(fontSize: 12))),
                    DropdownMenuItem(value: 'partially_delivered', child: Text('Partial', style: TextStyle(fontSize: 12))),
                    DropdownMenuItem(value: 'delivered', child: Text('Delivered', style: TextStyle(fontSize: 12))),
                    DropdownMenuItem(value: 'cancelled', child: Text('Cancelled', style: TextStyle(fontSize: 12))),
                    if (_isAdmin) DropdownMenuItem(value: 'review', child: Text('Flagged for review', style: TextStyle(fontSize: 12))),
                  ],
                  onChanged: (v) => setState(() => _statusFilter = v ?? 'all'),
                )),
              ]),
            ),
            const Divider(height: 1),
            Expanded(
              child: _listLoading
                  ? const Center(child: BrandSpinner())
                  : _filteredOrders.isEmpty
                      ? const Center(child: BranchEmptyHint('No orders', style: TextStyle(color: AppTheme.textSecondary, fontSize: 13)))
                      : VoucherSortedList(items: _filteredOrders, builder: (vsRows) => ListView.separated(
                          itemCount: vsRows.length,
                          separatorBuilder: (_, __) => ErpLook.listDivider(),
                          itemBuilder: (_, i) {
                            final o = vsRows[i];
                            final isSelected = o['id'] == _selectedId;
                            final status = o['status'] as String? ?? 'draft';
                            return InkWell(
                              onTap: () => _loadDetail(o['id'] as String),
                              child: Container(
                                color: ErpLook.modern ? null : (isSelected ? AppTheme.primary.withOpacity(0.06) : null),
                                decoration: ErpLook.rowDecoration(isSelected),
                                margin: ErpLook.rowMargin(),
                                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                  Row(children: [
                                    Text(o['voucher_number'] as String? ?? '-',
                                        style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13,
                                            color: status == 'cancelled' ? AppTheme.textSecondary : (isSelected ? AppTheme.primary : Colors.black87),
                                            decoration: status == 'cancelled' ? TextDecoration.lineThrough : null,
                                            decorationColor: AppTheme.danger, decorationThickness: 2)),
                                    const Spacer(),
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                      decoration: BoxDecoration(color: _statusColor(status).withOpacity(0.1), borderRadius: BorderRadius.circular(ErpLook.pill(4))),
                                      child: Text(status == 'partially_delivered' ? 'Partial' : status,
                                          style: TextStyle(color: _statusColor(status), fontSize: 10, fontWeight: FontWeight.w600)),
                                    ),
                                  ]),
                                  const SizedBox(height: 2),
                                  Text(o['customers']?['shop_name'] as String? ?? 'Walk-in',
                                      style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                                  Text(o['voucher_date'] != null
                                      ? DateFormat('d MMM yyyy').format(DateTime.parse(o['voucher_date'] as String)) : '',
                                      style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                                ]),
                              ),
                            );
                          })),
            ),
        ]),
        detailChild: _selectedId == null
            ? Center(child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                Icon(Icons.receipt_long_outlined, size: 48, color: AppTheme.border),
                const SizedBox(height: 12),
                const Text('Select a Sales Order or create new', style: TextStyle(color: AppTheme.textSecondary)),
                const SizedBox(height: 16),
                ElevatedButton.icon(onPressed: _createNew, icon: const Icon(Icons.add, size: 16), label: const Text('New Sales Order')),
              ]))
            : _detailLoading
                ? const Center(child: BrandSpinner())
                : _buildDetail(),
    );
  }

  /// A short-closed order that no admin has looked at yet.
  bool _soNeedsReview(Map o) => o['short_closed_at'] != null && o['short_close_reviewed_at'] == null;

  Widget _soFilterChip(String value, String label) {
    final active = _statusFilter == value;
    final count = value == 'all' ? _orders.length : value == 'review' ? _orders.where(_soNeedsReview).length : _orders.where((o) => o['status'] == value).length;
    return GestureDetector(
      onTap: () => setState(() => _statusFilter = value),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(
          color: active ? AppTheme.primary : Colors.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: active ? AppTheme.primary : AppTheme.border),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: active ? Colors.white : AppTheme.textSecondary)),
          const SizedBox(width: 5),
          Text('$count', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: active ? Colors.white70 : AppTheme.textSecondary)),
        ]),
      ),
    );
  }

  bool _doCreateBusy = false;

  /// A saved (confirmed) order with no Delivery Order yet: the Delivery Order step can create one.
  bool get _canMakeDoFromSo {
    final st = _detail['status'] as String? ?? 'draft';
    return _linkedDoId == null && (st == 'confirmed' || st == 'partially_delivered') && _detail['id'] != null;
  }

  Future<void> _createDoFromSo() async {
    if (_doCreateBusy || !_canMakeDoFromSo) return;
    final orgId = _orgId;
    final soId = _detail['id'] as String?;
    final branchId = _detail['branch_id'] as String? ?? _branchId;
    if (orgId == null || soId == null || branchId == null) { _showSnack('Select a branch first'); return; }
    // Same access rule as opening a Delivery Order.
    final role = ref.read(currentUserProvider)?.role;
    var allowed = role == WebUserRole.admin || role == WebUserRole.masterAdmin || role == WebUserRole.superAdmin;
    if (!allowed) {
      final access = ref.read(accessSyncProvider);
      allowed = access != null && access.canAccessRouteAt('/erp/delivery-orders', branchId);
    }
    if (!allowed) { _showSnack("You don't have access to Delivery Orders."); return; }
    final custName = (_detail['customers']?['shop_name'] as String?) ?? 'this customer';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Create Delivery Order?'),
        content: Text('${_detail['voucher_number']} for $custName has no Delivery Order yet.\n\nCreate a draft Delivery Order for it now and open it?'),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(true), child: const Text('Create and open')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _doCreateBusy = true);
    try {
      // The same credit-limit / overdue check as creating a Delivery Order from its own screen.
      final balAlert = await passesCreditAndAgingCheck(context, orgId, _detail['customer_id'] as String?, custName);
      if (!balAlert.proceed || !mounted) return;
      final client = Supabase.instance.client;
      final voucherNum = await VoucherPrefix.apply(orgId, await client.rpc('next_voucher_number',
          params: {'p_org_id': orgId, 'p_branch_id': branchId, 'p_type': 'DO', 'p_year': DateTime.now().year}), type: 'DO', year: DateTime.now().year);
      final id = 'do_${DateTime.now().millisecondsSinceEpoch}';
      await client.from('delivery_orders').insert({
        'id': id, 'org_id': orgId, 'branch_id': branchId,
        'voucher_number': voucherNum,
        'voucher_date': DateFormat('yyyy-MM-dd').format(DateTime.now()),
        'so_id': soId, 'customer_id': _detail['customer_id'],
        'remarks': _detail['remarks'],
        'status': 'saved', 'is_locked': false,
        'created_by': ref.read(currentUserProvider)?.id,
      });
      final logged1 = await balAlert.save(orgId: orgId, branchId: branchId, doId: id, doNumber: '$voucherNum',
          userId: ref.read(currentUserProvider)?.id, userName: ref.read(currentUserProvider)?.name);
      if (!logged1 && mounted) _showSnack('The Delivery Order was created, but the override could not be recorded. Tell your admin.');
      if (!mounted) return;
      _openDoc(context, ref, '/erp/delivery-orders', 'Delivery Orders', id);
    } catch (e) {
      _showSnack(friendlyError('Could not create the Delivery Order', e));
    } finally {
      if (mounted) setState(() => _doCreateBusy = false);
    }
  }

  Widget _buildDetail() => ErpLook.page(_buildDetailBody());

  Widget _buildDetailBody() {
    final status = _detail['status'] as String? ?? 'draft';
    final voucherNum = _detail['voucher_number'] as String? ?? '-';
    final isLocked = _detail['is_locked'] as bool? ?? false;
    final custId = _detail['customer_id'] as String?;

    String joinNn(List<String?> p) => p.where((s) => s != null && s.trim().isNotEmpty && s != '-').join(' · ');
    final soHeroDate = _detail['voucher_date'] != null ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : null;
    final soBarKids = <Widget>[
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            ErpLook.classicOnly(Text(voucherNum, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800))),
            ErpLook.classicOnly(const Text('Sales Order', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
          ]),
          const SizedBox(width: 16),
          _StatusChip(status: status.replaceAll('_', ' '), color: _statusColor(status)),
          if (isLocked) ...[const SizedBox(width: 8), const _LockedBadge()],
          const Spacer(),
          if (_schemesEnabled && _canEditLines) ...[
            Tooltip(
              message: _schemeAvail > 0 ? '$_schemeAvail scheme(s) now apply to this order — tap to review' : 'Check for applicable schemes',
              child: PulseAttention(
                active: _schemeAvail > 0 && _schemeAvailSig != _schemeSeenSig && !_schemeBusy,
                radius: 22,
                child: Badge(
                  isLabelVisible: _schemeAvail > 0,
                  label: Text('$_schemeAvail'),
                  backgroundColor: const Color(0xFFF59E0B),
                  child: OutlinedButton.icon(
                    onPressed: _schemeBusy ? null : _checkSchemes,
                    icon: _schemeBusy
                        ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                        : Icon(Icons.local_offer_outlined, size: 16, color: _schemeAvail > 0 ? const Color(0xFFB45309) : AppTheme.primary),
                    label: Text(_schemeAvail > 0 ? 'Schemes available' : 'Schemes'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: _schemeAvail > 0 ? const Color(0xFFB45309) : AppTheme.primary,
                      side: BorderSide(color: _schemeAvail > 0 ? const Color(0xFFF59E0B) : AppTheme.primary, width: _schemeAvail > 0 ? 1.6 : 1),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
          if (_canEdit) ...[
            ElevatedButton(onPressed: _confirmOrder, child: const Text('Confirm Order')),
            const SizedBox(width: 8),
            OutlinedButton(onPressed: _cancelOrder, style: OutlinedButton.styleFrom(foregroundColor: AppTheme.danger), child: const Text('Cancel')),
            const SizedBox(width: 8),
          ],
          if (_canShortClose) ...[
            OutlinedButton(onPressed: _shortCloseSo, style: OutlinedButton.styleFrom(foregroundColor: Colors.orange.shade800), child: const Text('Short close')),
            const SizedBox(width: 8),
          ],
          if (!_isDraft && !isLocked && !_hasDo && status != 'cancelled') ...[
            OutlinedButton(onPressed: _cancelOrder, style: OutlinedButton.styleFrom(foregroundColor: AppTheme.danger), child: const Text('Cancel')),
            const SizedBox(width: 8),
          ],
          if (_isDraft)
            IconButton(
              icon: Icon(isLocked ? Icons.lock_open : Icons.lock_outline, color: isLocked ? Colors.orange : AppTheme.textSecondary),
              tooltip: isLocked ? 'Unlock' : 'Lock',
              onPressed: _toggleLock,
            ),
          if (!_isDraft && status != 'cancelled')
            IconButton(
              icon: Icon(isLocked ? Icons.lock_open : Icons.lock_outline, color: isLocked ? Colors.orange : AppTheme.textSecondary),
              tooltip: isLocked ? 'Unlock' : 'Lock',
              onPressed: _toggleLock,
            ),
          if (_linkedDoId != null)
            IconButton(
              icon: const Icon(Icons.local_shipping_outlined, color: AppTheme.primary),
              tooltip: 'Go to Delivery Order',
              onPressed: () => _openDoc(context, ref, '/erp/delivery-orders', 'Delivery Orders', _linkedDoId),
            ),
          if (_canEditDate)
            IconButton(
              icon: const Icon(Icons.edit_calendar_outlined, color: AppTheme.textSecondary),
              tooltip: 'Edit date',
              onPressed: _pickDate,
            ),
          IconButton(
            icon: const Icon(Icons.print_outlined, color: AppTheme.textSecondary),
            tooltip: 'Print / PDF',
            onPressed: _printSO,
          ),
          if (_canDelete)
            IconButton(
              icon: const Icon(Icons.delete_outline, color: AppTheme.danger),
              tooltip: 'Delete',
              onPressed: _deleteSO,
            ),
    ];
    final soHero = ErpLook.modern
        ? ErpLook.hero(
            kind: 'Sales Order',
            number: voucherNum,
            subtitle: joinNn([_detail['customers']?['shop_name'] as String?, soHeroDate, _detail['branches']?['name'] as String?]),
            steps: [
              ErpFlowStep('Sales Order', voucherNum, ErpStepState.current),
              ErpFlowStep('Delivery Order', _linkedDoId != null ? 'Created' : (_canMakeDoFromSo ? 'Click to create' : 'Not created yet'), _linkedDoId != null ? ErpStepState.done : ErpStepState.todo,
                  onTap: _linkedDoId != null
                      ? () => _openDoc(context, ref, '/erp/delivery-orders', 'Delivery Orders', _linkedDoId)
                      : (_canMakeDoFromSo ? _createDoFromSo : null)),
              ErpFlowStep('Sales Invoice', _linkedSoSiId != null ? 'Created' : 'After delivery', _linkedSoSiId != null ? ErpStepState.done : ErpStepState.todo,
                  onTap: _linkedSoSiId == null ? null : () => _openDoc(context, ref, '/erp/sales-invoices', 'Sales Invoices', _linkedSoSiId)),
            ],
            bar: soBarKids.skip(2).toList(),
          )
        : const SizedBox.shrink();

    return Column(children: [
      if (ErpLook.modern) soHero,
      // ── Voucher AppBar ─────────────────────────────────────
      if (!ErpLook.modern) Container(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
        decoration: ErpLook.appBar(),
        child: AdaptiveHeaderRow(children: soBarKids),
      ),

      Expanded(
        child: SingleChildScrollView(
          padding: EdgeInsets.all(context.isMobile ? 12 : 24),
          child: ErpLook.columns(children: [
            if (_detail['short_closed_at'] != null) _shortCloseBanner(),
            // ── Header Fields ───────────────────────────────────
            Container(
              padding: const EdgeInsets.all(16),
              decoration: ErpLook.card(),
              child: Column(children: [
                if (!ErpLook.modern) ...[
                Row(children: [
                  Expanded(child: _InfoRow(label: 'Voucher No.', value: voucherNum)),
                  const SizedBox(width: 16),
                  Expanded(child: _InfoRow(label: 'Date', value: _detail['voucher_date'] != null
                      ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : '-')),
                  const SizedBox(width: 16),
                  Expanded(child: _InfoRow(label: 'Branch', value: _detail['branches']?['name'] as String? ?? '-')),
                ]),
                const SizedBox(height: 12),
                ],
                Row(children: [
                  Expanded(flex: 2, child: _canEditParty
                      ? _CustomerSelect(
                          customers: _customers,
                          selectedId: custId,
                          ensureLoaded: _ensureCustomers,
                          liveCustomers: () => _customers,
                          onChanged: (v) async {
                            setState(() => _detail['customer_id'] = v);
                            try {
                              await Supabase.instance.client.from('sales_orders').update({
                                'customer_id': v, 'updated_at': DateTime.now().toUtc().toIso8601String(),
                              }).eq('id', _detail['id']);
                              await _logAudit(_detail['id'] as String, 'SO', 'customer_changed',
                                  'Customer set to ${_customers.firstWhere((c) => c['id'] == v, orElse: () => {'shop_name': 'Walk-in'})['shop_name']}');
                            } catch (_) {}
                          },
                        )
                      : _InfoRow(
                          label: 'Customer',
                          value: _detail['customers']?['shop_name'] as String? ?? 'Walk-in',
                        )),
                  const SizedBox(width: 16),
                  // Customer code, fetched from the customer record (follows a change of customer).
                  Expanded(child: _InfoRow(label: 'Customer code', value: () {
                    String? code;
                    if (custId != null) {
                      for (final c in _customers) {
                        if (c['id'] == custId) { code = c['code'] as String?; break; }
                      }
                    }
                    code ??= _detail['customers']?['code'] as String?;
                    return (code != null && code.isNotEmpty) ? code : '-';
                  }())),
                  const SizedBox(width: 16),
                  Expanded(flex: 2, child: _canEdit
                      ? RemarksField(
                          key: ValueKey('so-remarks-${_detail['id']}'),
                          orgId: _orgId ?? '',
                          initial: _detail['remarks'] as String? ?? '',
                          hint: 'Remarks (saved as you type, copied to the DO and Invoice)',
                          onChanged: (v) => _detail['remarks'] = v,
                          onSave: _saveSoRemarks,
                        )
                      : _InfoRow(label: 'Remarks', value: _detail['remarks'] as String? ?? '-')),
                ]),
              ]),
            ),

            const SizedBox(height: 16),

            // ── Items Table ─────────────────────────────────────
            Container(
              decoration: ErpLook.card(),
              child: Column(children: [
                // Header
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  decoration: ErpLook.tableHead(),
                  child: Row(children: [
                    Expanded(flex: 4, child: Text(ErpLook.cap('Product'), style: ErpLook.th())),
                    Expanded(flex: 1, child: Text(ErpLook.cap('UOM'), style: ErpLook.th())),
                    if (_pack.qty) Expanded(flex: 2, child: Text(ErpLook.cap('Pack Qty'), style: ErpLook.th())),
                    if (_pack.size) Expanded(flex: 2, child: Text(ErpLook.cap('Pack Size'), style: ErpLook.th())),
                    Expanded(flex: 2, child: Text(ErpLook.cap(_pack.size || _pack.qty ? 'Unit Qty' : 'Qty Ordered'), style: ErpLook.th())),
                    if (_showPrices) Expanded(flex: 2, child: Text(ErpLook.cap('Rate'), style: ErpLook.th())),
                    if (_showPrices) Expanded(flex: 2, child: Text(ErpLook.cap('Amount'), style: ErpLook.th())),
                    SizedBox(width: _canEditLines ? 40 : 0),
                  ]),
                ),
                const Divider(height: 1),
                // Items (paid only — FOC lines render in their own section)
                ..._items.where((it) => it['is_foc'] != true).map((item) {
                  final qty = (item['quantity'] as num?)?.toDouble() ?? 0;
                  return Column(children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                      child: Row(children: [
                        Expanded(flex: 4, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(item['products']?['name'] as String? ?? '', style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                          if (item['products']?['sku'] != null)
                            Text(item['products']['sku'] as String, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                        ])),
                        Expanded(flex: 1, child: Text(item['uoms']?['abbreviation'] as String? ?? '-', style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13))),
                        if (_pack.qty) Expanded(flex: 2, child: Text(_pack.qtyText(item['product_id'], (_soLiveQtyOf(item))), style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13))),
                        if (_pack.size) Expanded(flex: 2, child: Text(_pack.sizeText(item['product_id']), style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13))),
                        Expanded(flex: 2, child: _canEditLines
                            ? SizedBox(height: 32, child: TextField(
                                controller: _qtyControllers[item['id'] as String],
                                decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6), border: OutlineInputBorder()),
                                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                onChanged: (v) => _soLiveQty(item['id'] as String, v),
                                onSubmitted: (_) => _soSaveQty(item['id'] as String, reload: true),
                                onEditingComplete: () { FocusScope.of(context).unfocus(); _soSaveQty(item['id'] as String, reload: true); },
                                onTapOutside: (_) => _soSaveQty(item['id'] as String, reload: false),
                              ))
                            : Text(_n4(qty), style: const TextStyle(fontWeight: FontWeight.w600))),
                        if (_showPrices) Expanded(flex: 2, child: Text(_n4(_rateOf(item)), style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13))),
                        if (_showPrices) Expanded(flex: 2, child: Text(_n4(_valueOf(item)), style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13))),
                        if (_canEditLines) SizedBox(width: 40, child: IconButton(
                          icon: const Icon(Icons.delete_outline, size: 16, color: AppTheme.danger),
                          onPressed: () => _deleteItem(item['id'] as String),
                        )),
                      ]),
                    ),
                    const Divider(height: 1),
                  ]);
                }),
                // Total quantity across all ordered lines
                if (_items.where((it) => it['is_foc'] != true).isNotEmpty)
                  Builder(builder: (_) {
                    final totalQty = _items.where((it) => it['is_foc'] != true)
                        .fold<double>(0, (s, it) => s + ((it['quantity'] as num?)?.toDouble() ?? 0));
                    return Container(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                      decoration: ErpLook.footRow(),
                      child: Row(children: [
                        Expanded(flex: 5 + _pack.extraFlex, child: const Text('Total Quantity', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12))),
                        Expanded(flex: 2, child: Text(
                            _n4(totalQty),
                            style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13))),
                        if (_showPrices) const Expanded(flex: 2, child: SizedBox.shrink()),
                        if (_showPrices) Expanded(flex: 2, child: Text(
                            _n4(_items.where((it) => it['is_foc'] != true).fold<double>(0, (a, it) => a + _valueOf(it))),
                            style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13))),
                        if (_canEditLines) const SizedBox(width: 40),
                      ]),
                    );
                  }),
                // Add row
                if (_canEditLines) Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(children: [
                    Expanded(flex: 4, child: Builder(builder: (ctx) {
                      final sel = _addProductId == null ? null : _products.firstWhere((x) => x['id'] == _addProductId, orElse: () => <String, dynamic>{});
                      final name = (sel == null || sel.isEmpty) ? null : sel['name'] as String?;
                      return InkWell(
                        onTap: () => _pickAddProduct(),
                        child: InputDecorator(
                          decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 10), border: OutlineInputBorder()),
                          child: Row(children: [
                            Expanded(child: Text(name ?? '+ Add product', maxLines: 1, overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 13, color: name == null ? AppTheme.primary : Colors.black87))),
                            const Icon(Icons.arrow_drop_down, size: 20, color: AppTheme.textSecondary),
                          ]),
                        ),
                      );
                    })),
                    const SizedBox(width: 8),
                    Expanded(flex: 1, child: DropdownButtonFormField<String>(
                      value: _addUomId,
                      decoration: const InputDecoration(hintText: 'UOM', isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6)),
                      items: _uoms.map((u) => DropdownMenuItem(value: u['id'] as String, child: Text(u['abbreviation'] as String? ?? '', style: const TextStyle(fontSize: 13)))).toList(),
                      onChanged: (v) => setState(() => _addUomId = v),
                    )),
                    const SizedBox(width: 8),
                    Expanded(flex: 2, child: TextField(
                      controller: _addQtyCtrl,
                      focusNode: _addQtyFocus,
                      decoration: const InputDecoration(hintText: 'Qty', isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6), border: OutlineInputBorder()),
                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _addItemAndPickNext(),
                    )),
                    const SizedBox(width: 8),
                    Expanded(flex: 2, child: const SizedBox.shrink()),
                    SizedBox(width: 40, child: IconButton(
                      icon: const Icon(Icons.add_circle, color: AppTheme.primary, size: 20),
                      onPressed: () => _addItem(),
                      tooltip: 'Add item',
                    )),
                  ]),
                ),
              ]),
            ),

            if (_appliedSchemes.isNotEmpty) ...[
              const SizedBox(height: 16),
              _appliedSchemesBanner(),
            ],
            if (_focEnabled || _items.any((it) => it['is_foc'] == true)) ...[
              const SizedBox(height: 16),
              _buildFocSection(),
            ],

            const ErpSideBreak(),
            const SizedBox(height: 16),
            _VoucherInfoStrip(
              salesperson: _meta.salespersonName,
              salespersonDiagnostic: _meta.diagnostic,
              customerAddress: _detail['customers']?['address'] as String?,
              customerContact: _detail['customers']?['contact_person'] as String?,
              customerPhone: _detail['customers']?['phone'] as String?,
              preparedBy: _meta.preparedBy,
              createdAt: _detail['created_at'] != null
                  ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(_detail['created_at'] as String).toLocal())
                  : null,
            ),
            const SizedBox(height: 16),
            _AuditTrailList(voucherId: _detail['id'] as String, voucherType: 'SO'),
          ]),
        ),
      ),
    ]);
  }
}

// ─── Delivery Orders (Master-Detail) ─────────────────────────────────────────

class ErpDeliveryOrdersScreen extends ConsumerStatefulWidget {
  const ErpDeliveryOrdersScreen({super.key, this.focusId});
  final String? focusId;
  @override
  ConsumerState<ErpDeliveryOrdersScreen> createState() => _ErpDeliveryOrdersScreenState();
}

class _ErpDeliveryOrdersScreenState extends ConsumerState<ErpDeliveryOrdersScreen> {
  List<Map<String, dynamic>> _orders = [];
  String? _selectedId;
  Map<String, dynamic> _detail = {};
  Map<String, dynamic> _linkedSo = {};
  Map<String, double> _stockByProduct = {};
  List<Map<String, dynamic>> _items = [];
  List<Map<String, dynamic>> _soItems = [];
  List<Map<String, dynamic>> _soSchemes = []; // schemes applied on the linked Sales Order
  List<Map<String, dynamic>> _overrides = []; // credit / aging alert overrides saved for this DO
  VoucherMeta _meta = VoucherMeta();
  bool _listLoading = true;
  bool _detailLoading = false;
  bool _datesEditable = false;
  String _search = '';
  String _statusFilter = 'all';
  // inline delivery qty
  final Map<String, TextEditingController> _deliverQtyCtrl = {};
  // Barcode scanning (side by side with typing): scan an item → its quantity
  // goes up by 1 and the cursor jumps to that quantity so it can be typed;
  // Enter goes back to the scan box. Saving stays manual.
  bool _scanMode = false;
  final Map<String, FocusNode> _qtyFocus = {};
  final _doScanKey = GlobalKey<ScanBarState>();
  // Carton labels scanned on this delivery (whole carton, or opened + loose pieces).
  late final CartonScanController _cartons = CartonScanController()
    ..add = _cartonAdd
    ..remove = _cartonRemove
    ..refuse = _cartonRefuse;
  String? _lastScannedSoItem;
  Timer? _searchDebounce;
  // collect-amount at DO approval (default off = non-collection delivery)
  bool _collectEnabled = false;
  num? _collectAmount;
  String? _linkedSiId; // most recent live SI id, for the jump-to-SI button
  bool _deliveryFlow = true; // org.delivery_flow_enabled (default on)
  // ── DO supervision (org.do_supervise_flow): a NON-BLOCKING review mark.
  // Admins/master admins can always supervise; org.do_supervisor_users
  // (comma-separated user ids from Admin Settings) adds specific users.
  bool _doSuperviseFlow = false;
  bool _doSuperviseBusy = false;
  bool _canSupervise = false;
  String _doSupFilter = 'all'; // supervision filter: all | yes | no
  // Batch & warranty tracking: serials scanned before saving this DO.
  bool _btOn = false;
  Map<String, List<String>>? _pendingSerials;
  // Optional Vehicle Details (SQL 401) — shown on screen/print only when filled.
  final _drvNameCtrl = TextEditingController();
  final _drvContactCtrl = TextEditingController();
  final _vehicleNoCtrl = TextEditingController();
  bool _vehicleOpen = false;

  @override
  void initState() {
    super.initState();
    _loadList();
    _loadVoidRight();
    if (widget.focusId != null) _loadDetail(widget.focusId!);
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    for (final c in _deliverQtyCtrl.values) {
      c.dispose();
    }
    for (final f in _qtyFocus.values) {
      f.dispose();
    }
    _drvNameCtrl.dispose(); _drvContactCtrl.dispose(); _vehicleNoCtrl.dispose();
    super.dispose();
  }

  String? get _branchId => ref.read(selectedBranchProvider)?['id'] as String?;
  String? get _orgId => ref.read(currentUserProvider)?.orgId;

  Future<void> _loadList() async {
    final orgId = _orgId; final branchId = _branchId; if (orgId == null) return;
    const cols = '*, customers(shop_name), sales_orders(voucher_number)';
    try {
      final client = Supabase.instance.client;
      final s = sanitizeSearch(_search);
      // Supervision config fetched in parallel with the list rows.
      final cfgFuture = client.from('app_config').select('key,value').eq('org_id', orgId)
          .inFilter('key', ['org.do_supervise_flow', 'org.do_supervisor_users']);
      List<Map<String, dynamic>> out;
      if (s.isEmpty) {
        var q = client.from('delivery_orders').select(cols).eq('org_id', orgId);
        if (branchId != null) q = q.eq('branch_id', branchId);
        final res = await q.order('created_at', ascending: false).limit(kSalesRecentCap);
        out = List<Map<String, dynamic>>.from(res);
      } else {
        // Search by DO number, parent SO number, or customer — across the table.
        final custIds = await matchCustomerIds(orgId, s);
        final soIds = await matchSalesOrderIds(orgId, s);
        final futures = <Future<dynamic>>[];
        var byNum = client.from('delivery_orders').select(cols).eq('org_id', orgId);
        if (branchId != null) byNum = byNum.eq('branch_id', branchId);
        futures.add(byNum.ilike('voucher_number', '%$s%').order('created_at', ascending: false).limit(kSalesRecentCap));
        if (custIds.isNotEmpty) {
          var b = client.from('delivery_orders').select(cols).eq('org_id', orgId);
          if (branchId != null) b = b.eq('branch_id', branchId);
          futures.add(b.inFilter('customer_id', custIds).order('created_at', ascending: false).limit(kSalesRecentCap));
        }
        if (soIds.isNotEmpty) {
          var b = client.from('delivery_orders').select(cols).eq('org_id', orgId);
          if (branchId != null) b = b.eq('branch_id', branchId);
          futures.add(b.inFilter('so_id', soIds).order('created_at', ascending: false).limit(kSalesRecentCap));
        }
        final results = await Future.wait(futures);
        out = mergeVouchersById([for (final r in results) r as List]);
      }
      bool supFlow = _doSuperviseFlow; bool canSup = _canSupervise;
      try {
        final cfg = await cfgFuture;
        final m = {for (final r in cfg as List) r['key'] as String: (r['value'] as String? ?? '')};
        supFlow = m['org.do_supervise_flow'] == 'true';
        final role = ref.read(currentUserProvider)?.role;
        final uid = ref.read(currentUserProvider)?.id;
        final extraIds = (m['org.do_supervisor_users'] ?? '')
            .split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
        canSup = role == WebUserRole.masterAdmin || role == WebUserRole.admin ||
            (uid != null && extraIds.contains(uid));
      } catch (_) {}
      if (!mounted) return;
      setState(() { _orders = out; _doSuperviseFlow = supFlow; _canSupervise = canSup; _listLoading = false; });
    } catch (_) { if (mounted) setState(() => _listLoading = false); }
  }

  Future<void> _loadDetail(String id) async {
    if (_selectedId != id) _cartons.reset();
    setState(() { _detailLoading = true; _selectedId = id; });
    try {
      final client = Supabase.instance.client;
      final orgId = _orgId ?? '';
      // Linked-SI lookup overlaps the whole load; tolerant (never fails the open).
      final Future<dynamic> sisF = client.from('sales_invoices')
          .select('id, is_voided, created_at').eq('do_id', id).order('created_at', ascending: false)
          .then<dynamic>((v) => v).catchError((_) => const <dynamic>[]);
      final do_ = await client.from('delivery_orders')
          .select('*, customers(shop_name), sales_orders(voucher_number, customer_id), branches(name)')
          .eq('id', id).single();
      final soId = do_['so_id'] as String;
      // DO items, SO items and the SO header are independent — fetch together.
      final core = await Future.wait<dynamic>([
        client.from('delivery_order_items').select('*, products(name, sku), uoms(abbreviation)').eq('delivery_order_id', id),
        client.from('sales_order_items').select('*, products(name, sku, barcode), uoms(abbreviation)').eq('sales_order_id', soId),
        client.from('sales_orders').select('*, customers(shop_name, code, address, contact_person, phone), branches(name)').eq('id', soId).single(),
      ]);
      // Lines follow the Sales Order's entry order, so the DO reads the same as the order it came from.
      final soItems = LineOrder.byEntry(List<Map<String, dynamic>>.from(core[1] as List));
      final items = LineOrder.followingLines(List<Map<String, dynamic>>.from(core[0] as List), soItems, 'so_item_id');
      final so = core[2] as Map<String, dynamic>;
      // Saved DO lines carry no scheme tags of their own: read them from the order lines they came from.
      {
        final tagBySo = {for (final si in soItems) '${si['id']}': si};
        for (final it in items) {
          final src = tagBySo['${it['so_item_id']}'];
          if (src != null && src['incentive_excluded'] == true) {
            it['incentive_excluded'] = true;
            it['scheme_id'] = src['scheme_id'];
            it['scheme_name'] = src['scheme_name'];
          }
        }
      }

      // Fetch current branch stock for all SO products
      final productIds = soItems.map((i) => i['product_id'] as String).toSet().toList();
      final stockMap = <String, double>{};
      if (productIds.isNotEmpty) {
        final stocks = await client.from('inventory_stock')
            .select('product_id, quantity')
            .eq('branch_id', do_['branch_id'] as String)
            .inFilter('product_id', productIds.cast<Object>());
        for (final s in stocks as List) {
          stockMap[s['product_id'] as String] = (s['quantity'] as num?)?.toDouble() ?? 0;
        }
      }

      // Build delivery qty controllers for available SO items
      final existingSoItemIds = (items).map((i) => i['so_item_id'] as String).toSet();
      _deliverQtyCtrl.clear();
      _scanMode = false;
      _lastScannedSoItem = null;
      for (final soItem in soItems) {
        final ordered = (soItem['quantity'] as num?)?.toDouble() ?? 0;
        final delivered = (soItem['qty_delivered'] as num?)?.toDouble() ?? 0;
        final pending = ordered - delivered;
        if (!existingSoItemIds.contains(soItem['id'] as String) && pending > 0) {
          final pre = _editPrefill[do_['id']]?[soItem['id'] as String];
          _deliverQtyCtrl[soItem['id'] as String] = TextEditingController(
              text: _plain4(pre != null && pre > 0 && pre < pending ? pre : pending));
        }
      }

      final meta = await VoucherMeta.fetch(
        orgId: orgId,
        customerId: so['customer_id'] as String?,
        createdById: do_['created_by'] as String?,
      );

      List<Map<String, dynamic>> soSchemes = [];
      try {
        soSchemes = List<Map<String, dynamic>>.from(await client.from('scheme_redemptions')
            .select('id, scheme_id, scheme_name, benefit_type, meta')
            .eq('voucher_type', 'SO').eq('voucher_id', soId).order('applied_at', ascending: true));
      } catch (_) {}

      List<Map<String, dynamic>> overrides = [];
      try {
        overrides = List<Map<String, dynamic>>.from(await client.from('balance_alert_overrides')
            .select('issue_type, reason_code, reason_note, overridden_by_name, overridden_at')
            .eq('delivery_order_id', id).order('overridden_at', ascending: true));
      } catch (_) {}

      String? linkedSiId;
      final live = ((await sisF) as List).where((s) => s['is_voided'] != true).toList();
      if (live.isNotEmpty) linkedSiId = live.first['id'] as String?;

      setState(() {
        _detail = Map<String,dynamic>.from(do_);
        _items = List<Map<String,dynamic>>.from(items);
        _soItems = List<Map<String,dynamic>>.from(soItems);
        _linkedSo = Map<String,dynamic>.from(so);
        _soSchemes = soSchemes;
        _overrides = overrides;
        _stockByProduct = stockMap;
        _meta = meta;
        _collectAmount = (do_['collect_amount'] as num?);
        _collectEnabled = _collectAmount != null;
        _linkedSiId = linkedSiId;
        _drvNameCtrl.text = (do_['vehicle_driver_name'] as String?) ?? '';
        _drvContactCtrl.text = (do_['vehicle_driver_contact'] as String?) ?? '';
        _vehicleNoCtrl.text = (do_['vehicle_number'] as String?) ?? '';
        _vehicleOpen = _vt(do_['vehicle_driver_name']) != null || _vt(do_['vehicle_driver_contact']) != null || _vt(do_['vehicle_number']) != null;
        _detailLoading = false;
      });
      // Read the delivery-flow + voucher-date org settings.
      try {
        final cfg = await client.from('app_config').select('key,value')
            .eq('org_id', _orgId ?? '')
            .inFilter('key', ['org.delivery_flow_enabled', 'org.voucher_dates_editable', 'org.do_supervise_flow', 'org.do_supervisor_users', 'org.batch_tracking']);
        bool flow = true, datesEd = false, supFlow = false, btOn = false;
        String supUsers = '';
        for (final r in cfg as List) {
          if (r['key'] == 'org.delivery_flow_enabled') flow = r['value'] != 'false';
          if (r['key'] == 'org.voucher_dates_editable') datesEd = r['value'] == 'true';
          if (r['key'] == 'org.do_supervise_flow') supFlow = r['value'] == 'true';
          if (r['key'] == 'org.do_supervisor_users') supUsers = (r['value'] as String?) ?? '';
          if (r['key'] == 'org.batch_tracking') btOn = r['value'] == 'true';
        }
        final role = ref.read(currentUserProvider)?.role;
        final uid = ref.read(currentUserProvider)?.id;
        final extraIds = supUsers.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toSet();
        final canSup = role == WebUserRole.masterAdmin || role == WebUserRole.admin ||
            (uid != null && extraIds.contains(uid));
        if (mounted) setState(() { _deliveryFlow = flow; _datesEditable = datesEd; _doSuperviseFlow = supFlow; _canSupervise = canSup; _btOn = btOn; });
      } catch (_) {}
      await _refreshPackInfo();
      _loadVoidRight(); // re-read on every open, so a change in Admin Settings shows without a relogin
    } catch (_) { setState(() => _detailLoading = false); }
  }

  static String? _vt(Object? v) { final x = '${v ?? ''}'.trim(); return x.isEmpty ? null : x; }

  Future<void> _saveVehicle() async {
    final id = _detail['id'] as String?;
    if (id == null) return;
    final data = {
      'vehicle_driver_name': _vt(_drvNameCtrl.text),
      'vehicle_driver_contact': _vt(_drvContactCtrl.text),
      'vehicle_number': _vt(_vehicleNoCtrl.text),
    };
    try {
      await Supabase.instance.client.from('delivery_orders').update(data).eq('id', id);
      setState(() => _detail.addAll(data));
      _showSnack('Vehicle details saved');
    } catch (e) { _showSnack(friendlyError('Could not save vehicle details', e)); }
  }

  /// Fill the vehicle details from a company vehicle (Fleet). Everything stays editable, and
  /// a hired van is simply typed in by hand.
  Future<void> _pickCompanyVehicle() async {
    final oid = _orgId;
    if (oid == null) return;
    final db = Supabase.instance.client;
    List<Map<String, dynamic>> vehicles;
    try {
      vehicles = List<Map<String, dynamic>>.from(await db.from('fleet_vehicles')
          .select('id, reg_no, vehicle_type, make, model, branch_id, driver_ids')
          .eq('org_id', oid).eq('is_active', true).order('reg_no'));
    } catch (e) { _showSnack(friendlyError('Could not load company vehicles', e)); return; }
    if (!mounted) return;
    if (vehicles.isEmpty) { _showSnack('No company vehicles yet. Add them under Fleet, or type the details by hand.'); return; }
    final v = await showDialog<Map<String, dynamic>>(context: context, builder: (ctx) {
      var q = '';
      return StatefulBuilder(builder: (ctx, setD) {
        final shown = vehicles.where((x) {
          final t = '${x['reg_no']} ${x['make'] ?? ''} ${x['model'] ?? ''} ${x['vehicle_type'] ?? ''}'.toLowerCase();
          return t.contains(q.toLowerCase());
        }).toList();
        return AlertDialog(
          title: const Text('Company vehicles'),
          content: SizedBox(width: 420, height: 380, child: Column(children: [
            TextField(autofocus: true, decoration: const InputDecoration(isDense: true, prefixIcon: Icon(Icons.search, size: 18),
                hintText: 'Search vehicle', border: OutlineInputBorder()), onChanged: (t) => setD(() => q = t)),
            const SizedBox(height: 8),
            Expanded(child: ListView(children: [
              for (final x in shown) ListTile(
                dense: true,
                leading: const Icon(Icons.local_shipping_outlined),
                title: Text('${x['reg_no']}', style: const TextStyle(fontWeight: FontWeight.w700)),
                subtitle: Text([x['make'], x['model'], x['vehicle_type']].where((e) => '${e ?? ''}'.trim().isNotEmpty).join(' · ')),
                onTap: () => Navigator.of(ctx, rootNavigator: true).pop(x),
              ),
              if (shown.isEmpty) const Padding(padding: EdgeInsets.all(16), child: Text('No match')),
            ])),
          ])),
          actions: [TextButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(), child: const Text('Cancel'))],
        );
      });
    });
    if (v == null || !mounted) return;
    _vehicleNoCtrl.text = '${v['reg_no'] ?? ''}';
    // Drivers assigned to the vehicle: name from users, phone from the employee record when there is one.
    final ids = [for (final d in (v['driver_ids'] as List? ?? const [])) '$d'];
    if (ids.isNotEmpty) {
      try {
        final us = List<Map<String, dynamic>>.from(await db.from('users').select('id, name').inFilter('id', ids));
        final phones = <String, String>{};
        try {
          final em = await db.from('employees').select('login_user_id, phone').inFilter('login_user_id', ids);
          for (final r in em as List) {
            final ph = '${r['phone'] ?? ''}'.trim();
            if (ph.isNotEmpty) phones['${r['login_user_id']}'] = ph;
          }
        } catch (_) {}
        Map<String, dynamic>? pick;
        if (us.length == 1) {
          pick = us.first;
        } else if (us.length > 1 && mounted) {
          pick = await showDialog<Map<String, dynamic>>(context: context, builder: (ctx) => SimpleDialog(
            title: const Text('Which driver?'),
            children: [
              for (final u in us) SimpleDialogOption(
                onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(u),
                child: Text('${u['name']}${phones['${u['id']}'] != null ? '  ·  ${phones['${u['id']}']}' : ''}')),
              SimpleDialogOption(
                onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(),
                child: const Text('Leave driver blank', style: TextStyle(color: AppTheme.textSecondary))),
            ],
          ));
        }
        if (pick != null) {
          _drvNameCtrl.text = '${pick['name'] ?? ''}';
          _drvContactCtrl.text = phones['${pick['id']}'] ?? '';
        }
      } catch (_) {}
    }
    if (mounted) setState(() {});
    await _saveVehicle();
  }

  Widget _vehicleSection() {
    if (!_vehicleOpen) {
      return Align(alignment: Alignment.centerLeft, child: TextButton.icon(
        onPressed: () => setState(() => _vehicleOpen = true),
        icon: const Icon(Icons.local_shipping_outlined, size: 16),
        label: const Text('Add vehicle details', style: TextStyle(fontSize: 12.5))));
    }
    InputDecoration dec(String l) => InputDecoration(isDense: true, border: const OutlineInputBorder(), labelText: l);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: ErpLook.card(),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Icon(Icons.local_shipping_outlined, size: 16, color: AppTheme.textSecondary),
          const SizedBox(width: 6),
          const Text('Vehicle Details', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
          const SizedBox(width: 6),
          const Text('(optional)', style: TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
          const Spacer(),
          TextButton.icon(onPressed: _pickCompanyVehicle, icon: const Icon(Icons.directions_car_outlined, size: 15),
              label: const Text('Company vehicle', style: TextStyle(fontSize: 12))),
          TextButton.icon(onPressed: _saveVehicle, icon: const Icon(Icons.save_outlined, size: 15), label: const Text('Save', style: TextStyle(fontSize: 12))),
        ]),
        const SizedBox(height: 6),
        LayoutBuilder(builder: (_, c) {
          final fields = [
            TextField(controller: _drvNameCtrl, decoration: dec('Driver name')),
            TextField(controller: _drvContactCtrl, keyboardType: TextInputType.phone, decoration: dec('Contact')),
            TextField(controller: _vehicleNoCtrl, textCapitalization: TextCapitalization.characters, decoration: dec('Vehicle #')),
          ];
          if (c.maxWidth < 560) {
            return Column(children: [for (final f in fields) Padding(padding: const EdgeInsets.only(bottom: 8), child: f)]);
          }
          return Row(children: [
            for (var i = 0; i < fields.length; i++) ...[
              if (i > 0) const SizedBox(width: 10),
              Expanded(child: fields[i]),
            ],
          ]);
        }),
      ]),
    );
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating));
  }

  Future<void> _pickDate() async {
    final cur = _detail['voucher_date'] != null ? DateTime.tryParse(_detail['voucher_date'] as String) : null;
    final picked = await showDatePicker(context: context, initialDate: cur ?? DateTime.now(),
        firstDate: DateTime(2020), lastDate: DateTime(2100));
    if (picked == null) return;
    final iso = DateFormat('yyyy-MM-dd').format(picked);
    try {
      await Supabase.instance.client.from('delivery_orders').update({'voucher_date': iso}).eq('id', _detail['id']);
      if (mounted) setState(() => _detail['voucher_date'] = iso);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  bool get _isLocked => _detail['is_locked'] as bool? ?? false;
  bool get _isSaved => (_detail['status'] as String? ?? 'saved') == 'saved';
  bool get _isAdmin { final r = ref.read(currentUserProvider)?.role; return r == WebUserRole.masterAdmin || r == WebUserRole.admin; }
  bool get _canEditDate => (_datesEditable || _isAdmin) && !_isLocked && !(_detail['is_voided'] as bool? ?? false);
  Set<String> _packCols = {}; // 'size' / 'qty': branch setting org.do_print_cols
  Map<String, double> _packOf = {}; // product id -> pieces per master pack
  Map<String, String> _packNameOf = {}; // product id -> pack name (Ctn, Bundle ...)
  bool get _showPackSize => _packCols.contains('size');
  bool get _showPackQty => _packCols.contains('qty');
  bool get _showPackUnit => _packCols.contains('unit');
  int get _packExtraFlex => (_showPackSize ? 2 : 0) + (_showPackQty ? 2 : 0) + (_showPackUnit ? 2 : 0);
  String _packUnitText(Object? pid) { final v = _packNameOf['$pid']; return (v == null || v.isEmpty) ? '-' : v; }
  String _packSizeText(Object? pid) { final v = _packOf['$pid']; return v == null ? '-' : _n4(v); }
  String _packQtyText(Object? pid, num? qty) {
    final v = _packOf['$pid'];
    if (v == null || qty == null) return '-';
    return _n4((qty.toDouble() / v * 100).round() / 100);
  }

  /// Reads the branch's extra-column choice and the pack sizes of this DO's products.
  Future<void> _refreshPackInfo() async {
    var cols = <String>{};
    final packs = <String, double>{};
    final names = <String, String>{};
    try {
      final bid = _detail['branch_id'] as String?;
      final oid = _orgId;
      if (bid != null && oid != null) {
        final cfg = await Supabase.instance.client.from('app_config').select('value')
            .eq('org_id', oid).eq('key', 'org.do_print_cols').eq('branch_id', bid).maybeSingle();
        cols = '${cfg?['value'] ?? ''}'.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
        if (cols.isNotEmpty) {
          final pids = <String>{
            for (final it in [..._items, ..._soItems]) if (it['product_id'] != null) '${it['product_id']}'
          };
          if (pids.isNotEmpty) {
            final pr = await Supabase.instance.client.from('products').select('id, units_per_carton, pack_name').inFilter('id', pids.toList());
            for (final r in pr as List) {
              final u = (r['units_per_carton'] as num?)?.toDouble();
              if (u != null && u > 0) packs['${r['id']}'] = u;
              final pn = '${r['pack_name'] ?? ''}'.trim();
              if (pn.isNotEmpty) names['${r['id']}'] = pn;
            }
          }
        }
      }
    } catch (_) { cols = <String>{}; }
    if (mounted) setState(() { _packCols = cols; _packOf = packs; _packNameOf = names; });
  }

  bool _extraVoider = false; // org.do_void_users_enabled + listed in org.do_void_users
  bool get _canDelete {
    final role = ref.read(currentUserProvider)?.role;
    return role == WebUserRole.masterAdmin || role == WebUserRole.admin || _extraVoider;
  }

  Future<void> _loadVoidRight() async {
    try {
      final oid = _orgId;
      final uid = ref.read(currentUserProvider)?.id;
      if (oid == null || uid == null) return;
      // Org-wide rows only (branch_id NULL or empty); no branch filter, because the user's branch
      // does not matter here: the list of users is what decides.
      final cfg = await Supabase.instance.client.from('app_config').select('key, value, branch_id')
          .eq('org_id', oid)
          .inFilter('key', ['org.do_void_users_enabled', 'org.do_void_users']);
      final m = {for (final r in cfg as List) if (r['branch_id'] == null || '${r['branch_id']}'.isEmpty) '${r['key']}': '${r['value'] ?? ''}'.trim()};
      final ids = (m['org.do_void_users'] ?? '').split(RegExp(r'[,\s;]+')).map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
      final on = m['org.do_void_users_enabled'] == 'true' && ids.contains(uid);
      if (mounted && on != _extraVoider) setState(() => _extraVoider = on);
    } catch (e) { debugPrint('void right: $e'); }
  }

  /// "Edit delivery": old quantities carried to the replacement draft (new DO id -> SO item id -> qty).
  static final Map<String, Map<String, double>> _editPrefill = {};

  /// Can reopen a saved delivery: admins, users chosen to void, and anyone while the DO is unlocked.
  bool get _canEditDelivery => _canDelete || !_isLocked;

  /// Saved Delivery Orders cannot be changed in place (stock and accounting are already posted).
  /// This reverses the delivery with the same routine as Void, then opens a fresh draft Delivery Order
  /// for the same Sales Order with the old quantities, vehicle, date and remarks filled in.
  Future<void> _editDelivery() async {
    final db = Supabase.instance.client;
    try {
      final sis = await db.from('sales_invoices').select('voucher_number, is_voided').eq('do_id', _detail['id']);
      final active = (sis as List).where((x) => x['is_voided'] != true).toList();
      if (active.isNotEmpty) {
        _showSnack('Cannot edit: Sales Invoice ${active.first['voucher_number']} exists. Void it first.');
        return;
      }
    } catch (e) { _showSnack(friendlyError('Could not check', e)); return; }

    final confirm = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Edit this delivery?'),
      content: Text('${_detail['voucher_number']} will be reversed (stock added back, accounting reversed) and kept as voided for the audit trail. '
          'A new draft Delivery Order opens with the same quantities, vehicle, date and remarks, ready for you to correct and save.'),
      actions: [
        TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Reverse and edit')),
      ],
    ));
    if (confirm != true || !mounted) return;

    final orgId = _orgId;
    final branchId = _detail['branch_id'] as String;
    final user = ref.read(currentUserProvider);
    final old = Map<String, dynamic>.from(_detail);
    final oldId = old['id'] as String;
    final oldNum = old['voucher_number'] as String? ?? '';
    final qtys = <String, double>{};
    for (final it in _items) {
      final sid = it['so_item_id'] as String?;
      if (sid != null) qtys[sid] = (qtys[sid] ?? 0) + ((it['qty_delivered'] as num?)?.toDouble() ?? 0);
    }
    SavingOverlay.show(context, label: 'Reversing delivery…');
    try {
      await db.rpc('void_delivery_order', params: {
        'p_do_id': oldId, 'p_user_id': user?.id,
        'p_moved_at': movedAtForVoucher(old['voucher_date'] as String?),
      });
      try { await db.rpc('carton_release_marks', params: {'p_org': orgId, 'p_doc_id': oldId}); } catch (_) {}
      final bankErr = await _bankCancelledVoucherNumber(orgId: orgId, branchId: branchId, voucherNumber: oldNum);
      if (bankErr != null) _showSnack('Bank # failed: $bankErr');
      await _logAudit(oldId, 'DO', 'voided', 'Voucher $oldNum reversed for editing -- GL & stock reversed');

      final year = DateTime.now().year;
      final num = await VoucherPrefix.apply(orgId, await db.rpc('next_voucher_number',
          params: {'p_org_id': orgId, 'p_branch_id': branchId, 'p_type': 'DO', 'p_year': year}), type: 'DO', year: year);
      final newId = 'do_${DateTime.now().millisecondsSinceEpoch}';
      await db.from('delivery_orders').insert({
        'id': newId, 'org_id': orgId, 'branch_id': branchId,
        'voucher_number': num,
        'voucher_date': old['voucher_date'],
        'so_id': old['so_id'], 'customer_id': old['customer_id'],
        'remarks': old['remarks'],
        'vehicle_driver_name': old['vehicle_driver_name'],
        'vehicle_driver_contact': old['vehicle_driver_contact'],
        'vehicle_number': old['vehicle_number'],
        'status': 'saved', 'is_locked': false,
        'created_by': user?.id,
      });
      await _logAudit(newId, 'DO', 'created', 'Replaces $oldNum (edited delivery)');
      _editPrefill[newId] = qtys;
      await _loadList();
      if (!mounted) return;
      SavingOverlay.hide();
      _showSnack('$oldNum reversed. Correct the quantities on $num and save.');
      _openDoc(context, ref, '/erp/delivery-orders', 'Delivery Orders', newId);
    } catch (e) {
      if (mounted) SavingOverlay.hide();
      _showSnack(friendlyError('Could not edit the delivery', e));
    }
  }

  Future<void> _markVoidReviewed() async {
    try {
      await Supabase.instance.client.from('delivery_orders').update({
        'void_reviewed_at': DateTime.now().toUtc().toIso8601String(),
        'void_reviewed_by': ref.read(currentUserProvider)?.id,
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'DO', 'void_reviewed', 'Void reviewed by admin');
      ref.invalidate(doVoidReviewPendingProvider);
      await _loadList();
      await _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Widget _voidReviewBanner() {
    final reviewed = _detail['void_reviewed_at'] != null;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: const Color(0xFFFEF2F2), borderRadius: BorderRadius.circular(8), border: Border.all(color: const Color(0xFFFCA5A5))),
      child: Row(children: [
        Icon(reviewed ? Icons.check_circle_outline : Icons.flag_outlined, size: 18, color: reviewed ? AppTheme.success : AppTheme.danger),
        const SizedBox(width: 8),
        Expanded(child: Text('Voided: ${_detail['void_reason']}. ${reviewed ? 'Reviewed by admin.' : 'Waiting for admin review.'}', style: const TextStyle(fontSize: 12.5))),
        if (!reviewed && _isAdmin) TextButton(onPressed: _markVoidReviewed, child: const Text('Mark reviewed')),
      ]),
    );
  }

  Future<void> _deleteDO() async {
    // Cascade check: a non-voided SI for this DO blocks deletion
    try {
      final sis = await Supabase.instance.client.from('sales_invoices').select('id, voucher_number, is_voided').eq('do_id', _detail['id']);
      final active = (sis as List).where((s) => s['is_voided'] != true).toList();
      if (active.isNotEmpty) {
        _showSnack('Cannot void: Sales Invoice ${active.first['voucher_number']} exists. Void it first.');
        return;
      }
    } catch (e) { _showSnack(friendlyError('Could not check', e)); return; }

    final reasonCtrl = TextEditingController();
    final confirm = await showDialog<bool>(context: context, builder: (_) => StatefulBuilder(builder: (ctx, setD) => AlertDialog(
      title: const Text('Void Delivery Order?'),
      content: SizedBox(width: 380, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Void ${_detail['voucher_number']}? Stock will be added back and the delivery\'s accounting reversed. An audit trail is kept; this cannot be undone. '
            'The void is flagged for admin review.'),
        const SizedBox(height: 12),
        TextField(controller: reasonCtrl, autofocus: true, minLines: 1, maxLines: 3, onChanged: (_) => setD(() {}),
            decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), labelText: 'Reason for voiding (required)')),
      ])),
      actions: [
        TextButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(false), child: const Text('Keep')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger),
            onPressed: reasonCtrl.text.trim().isEmpty ? null : () => Navigator.of(ctx, rootNavigator: true).pop(true), child: const Text('Void')),
      ],
    )));
    final voidReason = reasonCtrl.text.trim();
    reasonCtrl.dispose();
    if (confirm != true || voidReason.isEmpty) return;

    final orgId = _orgId;
    final branchId = _detail['branch_id'] as String;
    final userId = ref.read(currentUserProvider)?.id;

    try {
      // Atomic: void_delivery_order flips is_voided (firing the existing GL /
      // cost-layer reversal trigger), restores stock + SO qty_delivered, and
      // recalculates the SO status in ONE transaction. p_moved_at preserves the
      // voucher-date posting. Errors cleanly if already voided or an active SI exists.
      await Supabase.instance.client.rpc('void_delivery_order', params: {
        'p_do_id': _detail['id'],
        'p_user_id': userId,
        'p_moved_at': movedAtForVoucher(_detail['voucher_date'] as String?),
      });
      try {
        await Supabase.instance.client.rpc('carton_release_marks', params: {'p_org': orgId, 'p_doc_id': _detail['id']});
      } catch (_) {}

      // Bank voucher number — surface failures.
      final vNum = _detail['voucher_number'] as String? ?? '';
      final bankErr = await _bankCancelledVoucherNumber(
        orgId: orgId,
        branchId: branchId,
        voucherNumber: vNum,
      );
      if (bankErr != null) _showSnack('Bank # failed: $bankErr');

      await _logAudit(_detail['id'] as String, 'DO', 'voided', 'Voucher $vNum voided -- GL & stock reversed. Reason: $voidReason');
      // Flag the void for the admin's review list (the void itself has already happened).
      try {
        await Supabase.instance.client.from('delivery_orders').update({
          'void_reason': voidReason, 'void_by': userId,
          'void_reviewed_at': null, 'void_reviewed_by': null,
        }).eq('id', _detail['id']);
      } catch (_) { _showSnack('Voided, but the reason could not be saved for review.'); }
      ref.invalidate(doVoidReviewPendingProvider);
      _showSnack('Voided — stock and accounting reversed');
      await _loadList();
      await _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('Could not void', e)); }
  }

  // Serial numbers sent on this DO — view, and scan any not recorded yet.
  Future<void> _doSerials() async {
    final orgId = _orgId; final doId = _detail['id'] as String?;
    if (orgId == null || doId == null) return;
    final sold = await DispatchSerials.soldOn('do', doId);
    final soldCount = <String, int>{};
    for (final s in sold) { soldCount['${s['product_id']}'] = (soldCount['${s['product_id']}'] ?? 0) + 1; }
    final open = <String, (String, double)>{};
    for (final it in _items) {
      final pid = it['product_id'] as String?;
      if (pid == null) continue;
      final q = (it['qty_delivered'] as num?)?.toDouble() ?? 0;
      open[pid] = ('${it['products']?['name'] ?? ''}', (open[pid]?.$2 ?? 0) + q);
    }
    for (final pid in open.keys.toList()) {
      final left = open[pid]!.$2 - (soldCount[pid] ?? 0);
      if (left >= 1) { open[pid] = (open[pid]!.$1, left); } else { open.remove(pid); }
    }
    final tracked = await BatchTracking.trackedProducts(open.keys.toList());
    open.removeWhere((k, _) => tracked[k]?['batch_tracking'] != 'serial');
    final voided = _detail['is_voided'] == true;
    if (!mounted) return;
    final more = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: Text('Serial numbers · ${_detail['voucher_number'] ?? ''}'),
      content: SizedBox(width: 440, child: sold.isEmpty
          ? const Text('No serial numbers recorded on this delivery.', style: TextStyle(color: AppTheme.textSecondary))
          : SingleChildScrollView(child: Wrap(spacing: 6, runSpacing: 6, children: [
              for (final s in sold) ActionChip(visualDensity: VisualDensity.compact,
                  label: Text('${s['serial']}', style: const TextStyle(fontSize: 11.5)),
                  onPressed: () { Navigator.pop(ctx); context.go('/erp/batch-tracking?q=${Uri.encodeComponent('${s['serial']}')}'); }),
            ]))),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Close')),
        if (!voided && open.isNotEmpty)
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Scan units')),
      ],
    ));
    if (more != true || !mounted) return;
    final r = await DispatchSerials.scan(context, orgId: orgId, lines: open, mode: 'optional',
        title: 'Scan units · ${_detail['voucher_number'] ?? ''}');
    final serials = DispatchSerials.flat(r);
    if (serials.isEmpty) return;
    final n = await DispatchSerials.markSold(orgId: orgId, docType: 'do', docId: doId,
        docNumber: '${_detail['voucher_number'] ?? ''}',
        customerId: _detail['customer_id'] as String?, customerName: _detail['customers']?['shop_name'] as String?,
        date: DateTime.tryParse('${_detail['voucher_date'] ?? ''}'), serials: serials);
    _showSnack(n == null ? 'The serial numbers were not recorded. Please try again.' : '$n serial${n == 1 ? '' : 's'} recorded');
  }

  Future<void> _markDelivered() async {
    final confirm = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Mark as Delivered?'),
      content: Text('Mark ${_detail['voucher_number']} as delivered (self-pickup or '
          'manual fulfillment — no driver needed)?'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Mark Delivered')),
      ],
    ));
    if (confirm != true) return;
    try {
      await Supabase.instance.client.from('delivery_orders').update({
        'delivered_at': DateTime.now().toUtc().toIso8601String(),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      await _loadDetail(_detail['id'] as String);
      if (mounted) _showSnack('Marked delivered');
    } catch (e) {
      if (mounted) _showSnack(friendlyError('Could not mark delivered', e));
    }
  }

  Future<void> _printDO() async {
    final user = ref.read(currentUserProvider);
    // Optional master-pack columns, chosen per branch in Admin Settings (blank = usual print).
    await _refreshPackInfo();
    final packCols = _packCols;
    final packOf = _packOf;
    final packNameOf = _packNameOf;
    VoucherLine doLine(Map it) {
      final qty = (it['qty_delivered'] as num?)?.toDouble() ?? 0;
      final ps = packOf['${it['product_id']}'];
      return VoucherLine(
        product: it['products']?['name'] as String? ?? '-',
        sku: it['products']?['sku'] as String?,
        uom: it['uoms']?['abbreviation'] as String?,
        qty: qty,
        showPackSize: packCols.contains('size'),
        showPackQty: packCols.contains('qty'),
        showPackUnit: packCols.contains('unit'),
        packUnit: packNameOf['${it['product_id']}'],
        packSize: ps,
        packQty: ps == null ? null : (qty / ps * 100).round() / 100,
      );
    }
    // A DO that is not saved yet has no lines in the database: print what is on screen
    // (the quantities about to be delivered) under a DRAFT mark instead of an empty page.
    final unsaved = _items.isEmpty && _deliverQtyCtrl.isNotEmpty;
    final List<Map> src = unsaved
        ? [for (final e in _deliverQtyCtrl.entries)
            if ((double.tryParse(e.value.text.trim()) ?? 0) > 0)
              () {
                final so = _soItems.firstWhere((i) => i['id'] == e.key, orElse: () => <String, dynamic>{});
                return <String, dynamic>{...so, 'qty_delivered': double.tryParse(e.value.text.trim()) ?? 0};
              }()]
        : _items;
    final lines = src.where((it) => it['is_foc'] != true && it['products'] != null).map(doLine).toList();
    final focLines = src.where((it) => it['is_foc'] == true && it['products'] != null).map(doLine).toList();
    final date = _detail['voucher_date'] != null
        ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : null;
    final cust = _linkedSo['customers'] as Map?;
    final createdAt = _detail['created_at'] != null
        ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(_detail['created_at'] as String).toLocal()) : null;
    final soVoucher = _linkedSo['voucher_number'] as String?;
    final pdfRefs = <String, String>{
      if (soVoucher != null) 'SO #': soVoucher,
      if ((_detail['collect_amount'] as num?) != null)
        'Collect': 'Rs. ${(_detail['collect_amount'] as num).toStringAsFixed(0)}',
      // Vehicle Details — only the ones filled in.
      if (_vt(_detail['vehicle_driver_name']) != null) 'Driver': _vt(_detail['vehicle_driver_name'])!,
      if (_vt(_detail['vehicle_driver_contact']) != null) 'Driver contact': _vt(_detail['vehicle_driver_contact'])!,
      if (_vt(_detail['vehicle_number']) != null) 'Vehicle #': _vt(_detail['vehicle_number'])!,
    };
    await VoucherPdf.printVoucher(
      watermark: VoucherPdf.voidMark(_detail) ?? (unsaved ? 'DRAFT' : null),
      voucherNumber: _detail['voucher_number'] as String? ?? '-',
      voucherTypeLabel: 'Delivery Order',
      checkedByLabel: 'Received By',
      orgName: user?.orgName ?? 'Opstation',
      branchName: _detail['branches']?['name'] as String?,
      date: date,
      customerOrSupplier: cust?['shop_name'] as String? ?? 'Walk-in',
      customerCode: cust?['code'] as String?,
      customerAddress: cust?['address'] as String?,
      customerContact: cust?['contact_person'] as String?,
      customerPhone: cust?['phone'] as String?,
      salespersonName: _meta.salespersonName,
      status: unsaved ? 'draft' : (_detail['status'] as String? ?? '').replaceAll('_', ' '),
      lines: lines,
      focLines: focLines.isEmpty ? null : focLines,
      preparedBy: _meta.preparedBy,
      createdAt: createdAt,
      footerNote: _meta.doFooter,
      relatedRefs: pdfRefs.isEmpty ? null : pdfRefs,
    );
  }


  Future<void> _createNew() async {
    final orgId = _orgId; final branchId = _branchId;
    if (orgId == null || branchId == null) { _showSnack('Select a branch first'); return; }
    // Load confirmed SOs
    final sos = await Supabase.instance.client.from('sales_orders')
        .select('id, voucher_number, customer_id, customers(shop_name)').eq('org_id', orgId)
        .eq('branch_id', branchId).inFilter('status', ['confirmed', 'partially_delivered']);
    if (!mounted) return;
    if ((sos as List).isEmpty) { _showSnack('No confirmed Sales Orders available'); return; }
    String? soId;
    String soSearch = '';
    bool creating = false; // blocks double-click / second tap on Create
    showDialog(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (ctx, setS) {
          final filteredSos = (sos as List).where((s) =>
            matchesQuery('${s['voucher_number'] ?? ''} ${s['customers']?['shop_name'] ?? ''}', soSearch)).toList();
          return AlertDialog(
            title: const Text('New Delivery Order'),
            contentPadding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
            content: SizedBox(
              width: 520,
              height: 420,
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('Sales Order *', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
                const SizedBox(height: 6),
                TextField(
                  autofocus: true,
                  decoration: const InputDecoration(
                    hintText: 'Search by SO number or customer...',
                    prefixIcon: Icon(Icons.search, size: 18),
                    isDense: true,
                  ),
                  onChanged: (v) => setS(() => soSearch = v),
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: filteredSos.isEmpty
                      ? const Center(child: Text('No matching Sales Orders', style: TextStyle(color: AppTheme.textSecondary)))
                      : ListView.separated(
                          itemCount: filteredSos.length,
                          separatorBuilder: (_, __) => const Divider(height: 1),
                          itemBuilder: (_, i) {
                            final s = filteredSos[i];
                            final selected = s['id'] == soId;
                            return InkWell(
                              onTap: () => setS(() => soId = s['id'] as String),
                              child: Container(
                                color: selected ? AppTheme.primary.withOpacity(0.08) : null,
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                child: Row(children: [
                                  Icon(selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                                      size: 16, color: selected ? AppTheme.primary : AppTheme.textSecondary),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                      Text(s['voucher_number'] as String? ?? '-',
                                          style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: selected ? AppTheme.primary : Colors.black87)),
                                      Text(s['customers']?['shop_name'] as String? ?? 'Walk-in',
                                          style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary), overflow: TextOverflow.ellipsis),
                                    ]),
                                  ),
                                ]),
                              ),
                            );
                          },
                        ),
                ),
              ]),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(), child: const Text('Cancel')),
              ElevatedButton(
                onPressed: (soId == null || creating) ? null : () async {
                  if (creating) return;
                  creating = true;
                  setS(() {});
                  final year = DateTime.now().year;
                  try {
                    final so = sos.firstWhere((s) => s['id'] == soId);
                    // Warn if this SO already has an open (saved, not voided) DO.
                    try {
                      final open = await Supabase.instance.client.from('delivery_orders')
                          .select('voucher_number').eq('so_id', soId!).eq('status', 'saved')
                          .not('is_voided', 'is', true);
                      if ((open as List).isNotEmpty && ctx.mounted) {
                        final go = await showDialog<bool>(
                          context: ctx,
                          builder: (dCtx) => AlertDialog(
                            title: const Text('Open DO already exists'),
                            content: Text('${so['voucher_number']} already has an open Delivery Order (${open.map((r) => r['voucher_number']).join(', ')}). Create another?'),
                            actions: [
                              TextButton(onPressed: () => Navigator.of(dCtx, rootNavigator: true).pop(false), child: const Text('Cancel')),
                              ElevatedButton(onPressed: () => Navigator.of(dCtx, rootNavigator: true).pop(true), child: const Text('Create anyway')),
                            ],
                          ),
                        );
                        if (go != true) { creating = false; if (ctx.mounted) setS(() {}); return; }
                      }
                    } catch (_) {}
                    final custName = (so['customers']?['shop_name'] as String?) ?? 'this customer';
                    final balAlert = await passesCreditAndAgingCheck(
                        ctx, orgId, so['customer_id'] as String?, custName);
                    if (!balAlert.proceed) { creating = false; if (ctx.mounted) setS(() {}); return; } // user cancelled at the credit/aging alert
                    if (!ctx.mounted) return;
                    final voucherNum = await VoucherPrefix.apply(orgId, await Supabase.instance.client.rpc('next_voucher_number',
                        params: {'p_org_id': orgId, 'p_branch_id': branchId, 'p_type': 'DO', 'p_year': year}), type: 'DO', year: year);
                    final id = 'do_${DateTime.now().millisecondsSinceEpoch}';
                    await Supabase.instance.client.from('delivery_orders').insert({
                      'id': id, 'org_id': orgId, 'branch_id': branchId,
                      'voucher_number': voucherNum,
                      'voucher_date': DateFormat('yyyy-MM-dd').format(DateTime.now()),
                      'so_id': soId, 'customer_id': so['customer_id'],
                      'remarks': so['remarks'],
                      'status': 'saved', 'is_locked': false,
                      'created_by': ref.read(currentUserProvider)?.id,
                    });
                    final logged2 = await balAlert.save(orgId: orgId, branchId: branchId, doId: id, doNumber: '$voucherNum',
                        userId: ref.read(currentUserProvider)?.id, userName: ref.read(currentUserProvider)?.name);
                    if (!logged2 && mounted) _showSnack('The Delivery Order was created, but the override could not be recorded. Tell your admin.');
                    if (ctx.mounted) Navigator.of(ctx, rootNavigator: true).pop();
                    await _loadList();
                  _loadDetail(id);
                } catch (e) {
                  creating = false;
                  if (ctx.mounted) { setS(() {}); ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(content: Text(friendlyError('That did not save', e)))); }
                }
              },
              child: Text(creating ? 'Creating…' : 'Create'),
            ),
          ],
        );
        },
      ),
    );
  }

  Future<void> _logAudit(String voucherId, String type, String action, String? details) async {
    final orgId = _orgId; final userId = ref.read(currentUserProvider)?.id;
    if (orgId == null) return;
    try {
      await Supabase.instance.client.from('voucher_audit_log').insert({
        'org_id': orgId, 'voucher_type': type, 'voucher_id': voucherId,
        'action': action, 'details': details, 'performed_by': userId,
      });
    } catch (_) {}
  }

  // ── Supervision: a NON-BLOCKING review mark (org.do_supervise_flow).
  // Independent of approval/invoicing — the DO flows exactly as before.
  Future<void> _superviseDo() async {
    if (!_canSupervise) { _showSnack('You are not allowed to supervise'); return; }
    if (_doSuperviseBusy) return;
    setState(() => _doSuperviseBusy = true);
    final userId = ref.read(currentUserProvider)?.id;
    final userName = ref.read(currentUserProvider)?.name;
    final now = DateTime.now().toUtc().toIso8601String();
    String? sigUrl; String? stampUrl;
    try { final u = await Supabase.instance.client.from('users').select('signature_url').eq('id', userId ?? '').maybeSingle(); sigUrl = u?['signature_url'] as String?; } catch (_) {}
    try { final s = await Supabase.instance.client.from('app_config').select('value').eq('org_id', _orgId ?? '').eq('key', 'org.stamp_url').maybeSingle(); stampUrl = s?['value'] as String?; } catch (_) {}
    try {
      await Supabase.instance.client.from('delivery_orders').update({
        'supervised_by': userId, 'supervised_at': now,
        'supervised_by_name': userName,
        'supervised_signature_url': sigUrl,
        'supervised_stamp_url': stampUrl,
        'updated_at': now,
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'DO', 'supervised', 'Supervised by ${userName ?? userId ?? 'admin'}');
      if (mounted) {
        setState(() {
        _detail['supervised_by'] = userId; _detail['supervised_at'] = now;
        _detail['supervised_by_name'] = userName;
        _detail['supervised_signature_url'] = sigUrl;
        _detail['supervised_stamp_url'] = stampUrl;
        // Patch the list row too so an active "Pending" supervision filter
        // drops this DO instantly, without a reload.
        final idx = _orders.indexWhere((r) => r['id'] == _detail['id']);
        if (idx >= 0) _orders[idx]['supervised_at'] = now;
      });
      }
      ref.invalidate(doSupervisePendingProvider);
      _showSnack('Marked as supervised');
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
    finally { if (mounted) setState(() => _doSuperviseBusy = false); }
  }

  // ── Bulk supervision: mark every pending (unsupervised, non-voided) DO in the
  // current view as supervised in one action. Same non-blocking review mark.
  Future<void> _bulkSuperviseDo() async {
    if (!_canSupervise) { _showSnack('You are not allowed to supervise'); return; }
    if (_doSuperviseBusy) return;
    final ids = _orders
        .where((o) => o['supervised_at'] == null && o['is_voided'] != true)
        .map((o) => o['id'] as String).toList();
    if (ids.isEmpty) { _showSnack('Nothing pending to supervise'); return; }
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Supervise all pending?'),
      content: Text('Mark all ${ids.length} pending delivery order(s) as supervised? '
          'This is a review mark only — it does not affect delivery or invoicing.'),
      actions: [
        TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: Text('Supervise ${ids.length}')),
      ],
    ));
    if (ok != true) return;
    setState(() => _doSuperviseBusy = true);
    final userId = ref.read(currentUserProvider)?.id;
    final userName = ref.read(currentUserProvider)?.name;
    final now = DateTime.now().toUtc().toIso8601String();
    String? sigUrl; String? stampUrl;
    try { final u = await Supabase.instance.client.from('users').select('signature_url').eq('id', userId ?? '').maybeSingle(); sigUrl = u?['signature_url'] as String?; } catch (_) {}
    try { final s = await Supabase.instance.client.from('app_config').select('value').eq('org_id', _orgId ?? '').eq('key', 'org.stamp_url').maybeSingle(); stampUrl = s?['value'] as String?; } catch (_) {}
    try {
      // Chunk the id list so a large batch stays within request limits.
      for (var i = 0; i < ids.length; i += 100) {
        final chunk = ids.sublist(i, i + 100 > ids.length ? ids.length : i + 100);
        await Supabase.instance.client.from('delivery_orders').update({
          'supervised_by': userId, 'supervised_at': now,
          'supervised_by_name': userName,
          'supervised_signature_url': sigUrl,
          'supervised_stamp_url': stampUrl,
          'updated_at': now,
        }).inFilter('id', chunk);
        try {
          await Supabase.instance.client.from('voucher_audit_log').insert([
            for (final id in chunk)
              {
                'org_id': _orgId, 'voucher_type': 'DO', 'voucher_id': id,
                'action': 'supervised',
                'details': 'Bulk supervised by ${userName ?? userId ?? 'admin'}',
                'performed_by': userId,
              }
          ]);
        } catch (_) { /* audit is best-effort */ }
      }
      if (mounted) {
        setState(() {
        final idset = ids.toSet();
        for (final o in _orders) {
          if (idset.contains(o['id'])) {
            o['supervised_at'] = now; o['supervised_by'] = userId; o['supervised_by_name'] = userName;
          }
        }
        if (_detail.isNotEmpty && idset.contains(_detail['id'])) {
          _detail['supervised_by'] = userId; _detail['supervised_at'] = now;
          _detail['supervised_by_name'] = userName;
          _detail['supervised_signature_url'] = sigUrl;
          _detail['supervised_stamp_url'] = stampUrl;
        }
      });
      }
      ref.invalidate(doSupervisePendingProvider);
      _showSnack('Supervised ${ids.length} delivery order(s)');
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
    finally { if (mounted) setState(() => _doSuperviseBusy = false); }
  }

  Future<void> _clearDoSupervision() async {
    if (!_canSupervise) return;
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Clear supervision?'),
      content: const Text('Remove the supervised mark on this Delivery Order? This does not affect delivery or invoicing.'),
      actions: [TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Clear'))],
    ));
    if (ok != true) return;
    try {
      await Supabase.instance.client.from('delivery_orders').update({
        'supervised_by': null, 'supervised_at': null,
        'supervised_by_name': null, 'supervised_signature_url': null, 'supervised_stamp_url': null,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'DO', 'unsupervised', null);
      if (mounted) {
        setState(() {
        _detail['supervised_by'] = null; _detail['supervised_at'] = null;
        _detail['supervised_by_name'] = null; _detail['supervised_signature_url'] = null; _detail['supervised_stamp_url'] = null;
        final idx = _orders.indexWhere((r) => r['id'] == _detail['id']);
        if (idx >= 0) _orders[idx]['supervised_at'] = null;
      });
      }
      ref.invalidate(doSupervisePendingProvider);
      _showSnack('Supervision cleared');
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Widget _collectToggle() {
    return Row(mainAxisSize: MainAxisSize.min, children: [
      const Text('Collect', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
      Switch(
        value: _collectEnabled,
        onChanged: (v) async {
          if (v) {
            final amt = await _promptCollectAmount();
            if (amt != null && amt > 0) {
              setState(() { _collectEnabled = true; _collectAmount = amt; });
            }
          } else {
            setState(() { _collectEnabled = false; _collectAmount = null; });
          }
        },
      ),
      if (_collectEnabled && _collectAmount != null)
        InkWell(
          onTap: () async {
            final amt = await _promptCollectAmount();
            if (amt != null && amt > 0) setState(() => _collectAmount = amt);
          },
          child: Text('Rs. ${_collectAmount!.toStringAsFixed(0)}',
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
        ),
    ]);
  }

  Future<num?> _promptCollectAmount() async {
    final ctrl = TextEditingController(text: _collectAmount?.toStringAsFixed(0) ?? '');
    return showDialog<num>(context: context, builder: (ctx) => AlertDialog(
      title: const Text('Amount to collect'),
      content: TextField(
        controller: ctrl, autofocus: true,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        decoration: const InputDecoration(labelText: 'Amount (Rs.)', prefixText: 'Rs. '),
        onSubmitted: (_) => Navigator.pop(ctx, num.tryParse(ctrl.text.trim())),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.pop(ctx, num.tryParse(ctrl.text.trim())), child: const Text('Set')),
      ],
    ));
  }

  Future<void> _saveDeliveryOrder() async {
    if (!_deliverQtyCtrl.values.any((c) => (double.tryParse(c.text.trim()) ?? 0) > 0)) { _showSnack('Enter a delivery quantity for at least one product first.'); return; }
    // Batch tracking: scan the serial units going out (Admin Settings decides
    // off / optional / mandatory). Cancel stops the save.
    _pendingSerials = null;
    final scanMode = await DispatchSerials.mode(_orgId);
    if (scanMode != 'off' && _orgId != null) {
      final lines = <String, (String, double)>{};
      for (final e in _deliverQtyCtrl.entries) {
        final q = double.tryParse(e.value.text.trim()) ?? 0;
        if (q <= 0) continue;
        final so = _soItems.firstWhere((i) => i['id'] == e.key, orElse: () => {});
        if (so.isEmpty || so['product_id'] == null) continue;
        final pid = so['product_id'] as String;
        lines[pid] = ('${so['products']?['name'] ?? ''}', (lines[pid]?.$2 ?? 0) + q);
      }
      if (!mounted) return;
      final r = await DispatchSerials.scan(context, orgId: _orgId!, lines: lines, mode: scanMode,
          title: 'Scan units · ${_detail['voucher_number'] ?? ''}');
      if (r == null) return;
      _pendingSerials = r;
    }
    if (!mounted) return;
    SavingOverlay.show(context, label: 'Saving…');
    try {
      // Persist collect amount BEFORE _saveDelivery() — save_delivery_order locks
      // the DO as its idempotency claim, and a locked DO can't change other
      // columns (locked-DO rule), so this must happen while it's still unlocked.
      try {
        await Supabase.instance.client.from('delivery_orders').update({
          'collect_amount': _collectEnabled ? _collectAmount : null,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        }).eq('id', _detail['id']);
      } catch (_) {}
      await _saveDelivery(); // posts lines + locks atomically via the DB function
      try {
        final parts = <String>[];
        for (final e in _deliverQtyCtrl.entries) {
          final q = double.tryParse(e.value.text.trim()) ?? 0;
          if (q <= 0) continue;
          final so = _soItems.firstWhere((i) => i['id'] == e.key, orElse: () => {});
          final ordered = (so['quantity'] as num?)?.toDouble();
          parts.add('${so['products']?['name'] ?? 'Item'}: ${_n4(q)}${ordered == null ? '' : ' of ${_n4(ordered)}'}');
        }
        await _logAudit(_detail['id'] as String, 'DO', 'saved',
            parts.isEmpty ? 'Delivery Order saved' : 'Delivered — ${parts.join(', ')}');
      } catch (_) {}
      // Reload so the collect-amount chip and lock state reflect what was saved.
      // (Invoice is NOT auto-created — use the explicit "Create Invoice" button.)
      await _loadDetail(_detail['id'] as String);
    } finally {
      SavingOverlay.hide();
    }
  }

  // ── barcode scanning ──────────────────────────────────────────────────────
  List<Map<String, dynamic>> get _scanLines => _soItems.where((i) => _deliverQtyCtrl.containsKey(i['id'])).toList();
  double _pendingOf(Map i) => ((i['quantity'] as num?)?.toDouble() ?? 0) - ((i['qty_delivered'] as num?)?.toDouble() ?? 0);
  double _qtyOf(String soItemId) => double.tryParse(_deliverQtyCtrl[soItemId]?.text.trim() ?? '') ?? 0;
  FocusNode _focusFor(String soItemId) => _qtyFocus.putIfAbsent(soItemId, () => FocusNode());

  void _toggleScanMode() {
    setState(() {
      _scanMode = !_scanMode;
      _lastScannedSoItem = null;
      _cartons.reset();
      // Scanning counts from zero; typing (scan off) starts from the full pending.
      if (_scanMode) {
        for (final c in _deliverQtyCtrl.values) {
          c.text = '0';
        }
      }
    });
    if (_scanMode) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _doScanKey.currentState?.focusInput());
    }
  }

  /// Lines on this DO that a scanned code belongs to (barcode, then SKU).
  List<Map<String, dynamic>> _linesForCode(String code) {
    final c = code.trim().toLowerCase();
    if (c.isEmpty) return const [];
    bool hit(Map i, String k) => '${i['products']?[k] ?? ''}'.trim().toLowerCase() == c;
    final byBarcode = _scanLines.where((i) => hit(i, 'barcode')).toList();
    return byBarcode.isNotEmpty ? byBarcode : _scanLines.where((i) => hit(i, 'sku')).toList();
  }

  Future<double> _cartonAdd(String pid, double qty) async {
    var left = qty, added = 0.0;
    for (final line in _scanLines.where((l) => l['product_id'] == pid)) {
      final id = line['id'] as String;
      final room = _pendingOf(line) - _qtyOf(id);
      if (room <= 0) continue;
      final take = left < room ? left : room;
      if (!mounted) return added;
      setState(() { _deliverQtyCtrl[id]!.text = _plain4(_qtyOf(id) + take); _lastScannedSoItem = id; });
      added += take; left -= take;
      if (left <= 0) break;
    }
    return added;
  }

  Future<void> _cartonRemove(String pid, double qty) async {
    var left = qty;
    for (final line in _scanLines.where((l) => l['product_id'] == pid).toList().reversed) {
      final id = line['id'] as String;
      final have = _qtyOf(id);
      if (have <= 0) continue;
      final t = left < have ? left : have;
      if (!mounted) return;
      setState(() => _deliverQtyCtrl[id]!.text = _plain4(have - t));
      left -= t;
      if (left <= 0) break;
    }
  }

  String? _cartonRefuse(String pid) => _scanLines.any((l) => l['product_id'] == pid) ? null : 'not on this order';

  Future<ScanOutcome> _onDoScan(String code, double _) async {
    final org = _orgId;
    if (org != null && CartonScanController.looksLikeCarton(code)) {
      return _cartons.scan(org, code, docId: _detail['id'] as String?);
    }
    _cartons.otherScan();
    final lines = _linesForCode(code);
    if (lines.isEmpty) return ScanOutcome(false, 'Not on this order — $code');
    // First line of that product that still has room.
    final line = lines.firstWhere((i) => _qtyOf(i['id'] as String) < _pendingOf(i), orElse: () => const {});
    if (line.isEmpty) {
      final i = lines.first;
      return ScanOutcome(false, '${i['products']?['name'] ?? ''} already complete — ${_n4(_qtyOf(i['id'] as String))} of ${_n4(_pendingOf(i))}');
    }
    final id = line['id'] as String;
    final next = _qtyOf(id) + 1;
    setState(() {
      _deliverQtyCtrl[id]!.text = _plain4(next);
      _lastScannedSoItem = id;
    });
    _cartons.loosePiece('${line['product_id']}', 1);
    // Cursor to that quantity, selected, so the real count can be typed.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final f = _focusFor(id);
      f.requestFocus();
      final c = _deliverQtyCtrl[id]!;
      c.selection = TextSelection(baseOffset: 0, extentOffset: c.text.length);
    });
    return ScanOutcome(true, '✓ ${line['products']?['name'] ?? ''} · ${_n4(next)} of ${_n4(_pendingOf(line))} — type the quantity, or scan the next item');
  }

  /// Enter in a quantity box while scanning. A barcode scanner typing into the
  /// box is caught and treated as a scan; a real number is kept (capped at
  /// what is pending) and the cursor goes back to the scan box.
  void _onQtySubmitted(Map<String, dynamic> line, String value) {
    final id = line['id'] as String;
    final v = value.trim();
    final pending = _pendingOf(line);
    final looksLikeCode = _linesForCode(v).isNotEmpty || (v.length >= 6 && (double.tryParse(v) ?? 0) > pending);
    if (looksLikeCode) {
      // Undo what the scanner typed, then handle it as a scan.
      setState(() => _deliverQtyCtrl[id]!.text = _plain4(_scannedBefore[id] ?? 0));
      _doScanKey.currentState?.focusInput();
      _onDoScan(v, 1).then((r) {
        if (!mounted) return;
        if (r.ok) { ScanFeedback.ok(); } else { ScanFeedback.wrong(context); _showSnack(r.message); }
      });
      return;
    }
    final q = double.tryParse(v) ?? 0;
    if (q > pending) {
      setState(() => _deliverQtyCtrl[id]!.text = _plain4(pending));
      _showSnack('${line['products']?['name'] ?? ''}: only ${_n4(pending)} pending — set to ${_n4(pending)}');
    } else {
      setState(() {});
    }
    _doScanKey.currentState?.focusInput();
  }

  /// Quantity on each line just before its box got focus (to undo a scanner
  /// typing into it).
  final Map<String, double> _scannedBefore = {};

  Future<void> _saveDelivery() async {
    if (_deliverQtyCtrl.isEmpty) { _showSnack('No items to save'); return; }
    final orgId = _orgId;
    final branchId = _detail['branch_id'] as String;
    final userId = ref.read(currentUserProvider)?.id;

    // Batched: fetch on-hand for every product being delivered in ONE query,
    // then reuse it for both validation and line-building (was 2 reads/line).
    final stockMap = <String, double>{};
    final deliverPids = <String>{};
    for (final entry in _deliverQtyCtrl.entries) {
      if ((double.tryParse(entry.value.text.trim()) ?? 0) <= 0) continue;
      final so = _soItems.firstWhere((i) => i['id'] == entry.key, orElse: () => {});
      if (so.isNotEmpty) deliverPids.add(so['product_id'] as String);
    }
    if (deliverPids.isNotEmpty) {
      final stocks = await Supabase.instance.client.from('inventory_stock')
          .select('product_id, quantity')
          .eq('org_id', orgId!).eq('branch_id', branchId)
          .inFilter('product_id', deliverPids.toList());
      for (final s in stocks as List) {
        stockMap[s['product_id'] as String] = (s['quantity'] as num?)?.toDouble() ?? 0;
      }
    }
    double stockOf(String pid) => stockMap[pid] ?? 0;

    for (final entry in _deliverQtyCtrl.entries) {
      final soItemId = entry.key;
      final deliverQty = double.tryParse(entry.value.text.trim()) ?? 0;
      if (deliverQty <= 0) continue;
      final soItem = _soItems.firstWhere((i) => i['id'] == soItemId, orElse: () => {});
      if (soItem.isEmpty) continue;
      final ordered = (soItem['quantity'] as num?)?.toDouble() ?? 0;
      final alreadyDelivered = (soItem['qty_delivered'] as num?)?.toDouble() ?? 0;
      final pending = ordered - alreadyDelivered;
      if (deliverQty > pending) { _showSnack('${soItem['products']?['name']}: qty exceeds pending (${_n4(pending)})'); return; }
    }
    // Stock check per PRODUCT, not per line: a normal line and an FOC (free) line of the
    // same product draw from the same stock, so their quantities are added together.
    final demand = <String, double>{};
    final focDemand = <String, double>{};
    final pname = <String, String>{};
    for (final entry in _deliverQtyCtrl.entries) {
      final q = double.tryParse(entry.value.text.trim()) ?? 0;
      if (q <= 0) continue;
      final so = _soItems.firstWhere((i) => i['id'] == entry.key, orElse: () => {});
      if (so.isEmpty) continue;
      final pid = so['product_id'] as String;
      demand[pid] = (demand[pid] ?? 0) + q;
      if (so['is_foc'] == true) focDemand[pid] = (focDemand[pid] ?? 0) + q;
      pname[pid] = '${so['products']?['name'] ?? ''}';
    }
    // Admin setting: Delivery Orders may go out without stock, for all main groups or
    // only the ticked ones. Anything we cannot read stays blocked.
    var doNoStockAll = false;
    var doNoStockGroups = <String>{};
    var doNoStockOn = false;
    if (demand.entries.any((e) => e.value > stockOf(e.key))) {
      try {
        // Org-wide rows only: branch_id is NULL or empty, depending on how the row was first saved.
        final cfg = await Supabase.instance.client.from('app_config').select('key, value, branch_id')
            .eq('org_id', orgId!)
            .inFilter('key', ['org.do_allow_no_stock', 'org.do_no_stock_groups']);
        final m = {for (final r in cfg as List) if (r['branch_id'] == null || '${r['branch_id']}'.isEmpty) '${r['key']}': '${r['value'] ?? ''}'.trim()};
        doNoStockOn = m['org.do_allow_no_stock'] == 'true';
        final raw = m['org.do_no_stock_groups'] ?? 'all';
        if (raw.startsWith('[')) {
          doNoStockGroups = (jsonDecode(raw) as List).map((e) => '$e').toSet();
        } else {
          doNoStockAll = true;
        }
      } catch (_) { doNoStockOn = false; }
    }
    final groupOf = <String, String>{};
    if (doNoStockOn && !doNoStockAll && doNoStockGroups.isNotEmpty) {
      try {
        final gp = await Supabase.instance.client.from('products')
            .select('id, product_main_group').inFilter('id', demand.keys.toList());
        for (final r in gp as List) { groupOf['${r['id']}'] = '${r['product_main_group'] ?? ''}'; }
      } catch (_) { doNoStockOn = false; }
    }
    bool noStockOk(String pid) =>
        doNoStockOn && (doNoStockAll || doNoStockGroups.contains(groupOf[pid]));
    for (final e in demand.entries) {
      final available = stockOf(e.key);
      if (e.value > available) {
        if (noStockOk(e.key)) continue;
        final foc = focDemand[e.key] ?? 0;
        _showSnack('${pname[e.key]}: insufficient stock (${_n4(available)} available, ${_n4(e.value)} needed'
            '${foc > 0 ? ' incl. ${_n4(foc)} free' : ''})');
        return;
      }
    }

    // Build the delivery lines from the validated controllers.
    final lines = <Map<String, dynamic>>[];
    for (final entry in _deliverQtyCtrl.entries) {
      final soItemId = entry.key;
      final deliverQty = double.tryParse(entry.value.text.trim()) ?? 0;
      if (deliverQty <= 0) continue;
      final soItem = _soItems.firstWhere((i) => i['id'] == soItemId, orElse: () => {});
      if (soItem.isEmpty) continue;
      final ordered = (soItem['quantity'] as num?)?.toDouble() ?? 0;
      lines.add({
        'so_item_id': soItemId,
        'product_id': soItem['product_id'],
        'uom_id': soItem['uom_id'],
        'qty_ordered': ordered,
        'qty_available': stockOf(soItem['product_id'] as String),
        'qty_delivered': deliverQty,
        'is_foc': soItem['is_foc'] == true,
      });
    }
    if (lines.isEmpty) { _showSnack('No items to save'); return; }
    try {
      // Atomic + idempotent: the DB function locks the DO (its claim guard),
      // inserts the lines, posts movements + stock, and updates SO progress and
      // status in ONE transaction. p_moved_at carries the voucher-date posting
      // (movedAtForVoucher) so the ledger date is preserved. Double-click errors cleanly.
      await Supabase.instance.client.rpc('save_delivery_order', params: {
        'p_do_id': _detail['id'],
        'p_user_id': userId,
        'p_lines': lines,
        'p_moved_at': movedAtForVoucher(_detail['voucher_date'] as String?),
      });
      String? cartonErr;
      if (orgId != null && _cartons.marks.isNotEmpty) {
        cartonErr = await _cartons.apply(orgId, 'do', _detail['id'] as String, '${_detail['voucher_number'] ?? ''}');
      }
      final serials = DispatchSerials.flat(_pendingSerials);
      _pendingSerials = null;
      if (serials.isNotEmpty && orgId != null) {
        final n = await DispatchSerials.markSold(orgId: orgId, docType: 'do', docId: _detail['id'] as String,
            docNumber: '${_detail['voucher_number'] ?? ''}',
            customerId: _detail['customer_id'] as String?,
            customerName: _detail['customers']?['shop_name'] as String?,
            date: DateTime.tryParse('${_detail['voucher_date'] ?? ''}'), serials: serials);
        if (n == null) {
          _showSnack('Delivery saved, but the serial numbers were not recorded. Use the Serials button on this DO to record them.');
        } else {
          _showSnack('Delivery saved — stock deducted · $n serial${n == 1 ? '' : 's'} recorded');
        }
      } else {
        _showSnack('Delivery saved — stock deducted');
      }
      if (cartonErr != null) _showSnack(cartonErr);
      await _loadList();
      await _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _createInvoice({bool auto = false}) async {
    if (_items.isEmpty) { if (!auto) _showSnack('No items to invoice'); return; }
    // A DO may legitimately carry more than one invoice. But the auto path
    // (right after a DO save) must never silently create a second one — that
    // was the accidental-duplicate source. The manual button asks first.
    try {
      final existing = await Supabase.instance.client.from('sales_invoices')
          .select('voucher_number, is_voided').eq('do_id', _detail['id']);
      final live = (existing as List).where((s) => (s['is_voided'] as bool? ?? false) == false).toList();
      if (live.isNotEmpty) {
        if (auto) return; // first invoice already exists — don't auto-duplicate
        final nums = live.map((s) => s['voucher_number']).join(', ');
        final again = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
          title: const Text('Invoice already exists'),
          content: Text('This delivery order already has: $nums.\n\nCreate another invoice for it?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Create Another')),
          ],
        ));
        if (again != true) return;
      }
    } catch (_) {}
    final orgId = _orgId; final branchId = _detail['branch_id'] as String;
    final userId = ref.read(currentUserProvider)?.id;
    final year = DateTime.now().year;
    SavingOverlay.show(context, label: 'Creating invoice…');
    try {
      final voucherNum = await VoucherPrefix.apply(orgId, await Supabase.instance.client.rpc('next_voucher_number',
          params: {'p_org_id': orgId, 'p_branch_id': branchId, 'p_type': 'SI', 'p_year': year}), type: 'SI', year: year);
      final siId = 'si_${DateTime.now().millisecondsSinceEpoch}';
      double subtotal = 0;
      final Map<String, double> priceMap = {};
      // Batched: one read for all line prices instead of one per line.
      final pids = _items.map((i) => i['product_id'] as String).toSet().toList();
      if (pids.isNotEmpty) {
        final prods = await Supabase.instance.client
            .from('products').select('id, selling_price').inFilter('id', pids);
        for (final p in prods as List) {
          priceMap[p['id'] as String] = (p['selling_price'] as num?)?.toDouble() ?? 0;
        }
        // Overlay this customer's agreed price list (Customer 360 → Price List
        // toggle) OVER the product profile rates, so a designated SKU invoices at
        // the agreed price instead of the profile selling_price.
        try {
          final custId = _detail['customer_id'] as String?;
          if (custId != null && orgId != null) {
            final pref = await Supabase.instance.client.from('customer_price_prefs')
                .select('use_on_invoice').eq('org_id', orgId).eq('customer_id', custId).maybeSingle();
            if (((pref?['use_on_invoice'] as bool?) ?? false)) {
              final plRows = await Supabase.instance.client.from('customer_price_list')
                  .select('product_id, price').eq('org_id', orgId).eq('customer_id', custId)
                  .inFilter('product_id', pids.cast<Object>());
              for (final r in plRows as List) {
                priceMap[r['product_id'] as String] = (r['price'] as num?)?.toDouble() ?? 0;
              }
            }
          }
        } catch (_) {/* price-list tables may predate migrations 263/266 */}
      }
      // Customer discounts (Inventory → Discount Policies): pre-filled as the
      // line discount %; staff can still change it before saving the invoice.
      final custDisc = await loadCustomerDiscounts(_detail['customer_id'] as String?);
      double discountTotal = 0;
      // Scheme tags travel from the order line to the invoice line (dealer incentive).
      final soTags = <String, Map<String, dynamic>>{};
      try {
        final soItemIds = [for (final it in _items) if (it['so_item_id'] is String) it['so_item_id'] as String];
        if (soItemIds.isNotEmpty) {
          final tr = await Supabase.instance.client.from('sales_order_items')
              .select('id, scheme_id, scheme_name, incentive_excluded').inFilter('id', soItemIds).eq('incentive_excluded', true);
          for (final r in tr as List) { soTags['${r['id']}'] = Map<String, dynamic>.from(r as Map); }
        }
      } catch (_) {}
      // Instant-incentive customer: every invoice line is tagged (covers orders made before the switch was on).
      final instantCust = await isInstantIncentiveCustomer(_detail['customer_id'] as String?);
      final siItems = _items.asMap().entries.map((e) {
        final i = e.key; final item = e.value;
        final qty = (item['qty_delivered'] as num?)?.toDouble() ?? 0;
        final isFoc = item['is_foc'] == true;
        final price = isFoc ? 0.0 : (priceMap[item['product_id'] as String] ?? 0);
        final gross = isFoc ? 0.0 : qty * price;
        final discPct = isFoc ? 0.0 : (custDisc[item['product_id'] as String]?.percentFor(price) ?? 0.0);
        final discAmt = gross * discPct / 100;
        final lineTotal = gross - discAmt;
        subtotal += gross;
        discountTotal += discAmt;
        return {'id': 'sii_${DateTime.now().millisecondsSinceEpoch}_$i', 'product_id': item['product_id'],
            'uom_id': item['uom_id'], 'qty_delivered': qty, 'unit_price': price, 'discount': discPct, 'line_total': lineTotal,
            'is_foc': isFoc,
            // Every row carries the same keys: in a bulk insert a key missing from some rows is sent as null.
            'scheme_id': soTags[item['so_item_id']]?['scheme_id'],
            'scheme_name': soTags[item['so_item_id']]?['scheme_name'] ?? (instantCust ? kInstantIncentiveLabel : null),
            'incentive_excluded': soTags[item['so_item_id']] != null || instantCust};
      }).toList();
      await Supabase.instance.client.from('sales_invoices').insert({
        'id': siId, 'org_id': orgId, 'branch_id': branchId,
        'voucher_number': voucherNum, 'voucher_date': DateFormat('yyyy-MM-dd').format(DateTime.now()),
        'so_id': _detail['so_id'], 'do_id': _detail['id'], 'customer_id': _detail['customer_id'],
        'subtotal': subtotal, 'discount_total': discountTotal, 'grand_total': subtotal - discountTotal,
        'remarks': _detail['remarks'],
        'is_locked': false, 'created_by': userId,
      });
      // Batched: one insert for all invoice lines instead of one per line.
      if (siItems.isNotEmpty) {
        await Supabase.instance.client.from('sales_invoice_items')
            .insert([for (final it in siItems) {...it, 'invoice_id': siId}]);
      }
      // Update DO status based on SO fulfillment
      await Supabase.instance.client.from('delivery_orders').update({
        'status': 'invoiced',
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'DO', 'invoiced', 'Invoice $voucherNum created');
      // Log creation on the SI itself
      try {
        await Supabase.instance.client.from('voucher_audit_log').insert({
          'org_id': orgId, 'voucher_type': 'SI', 'voucher_id': siId,
          'action': 'created', 'details': 'Created from DO ${_detail['voucher_number']}',
          'performed_by': userId,
        });
      } catch (_) {}
      _showSnack('Invoice $voucherNum created');
      await _loadList();
      _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
    finally { SavingOverlay.hide(); }
  }

  Future<void> _toggleLock() async {
    if (!_isLocked && _items.isEmpty) { _showSnack('This voucher has no products. Add at least one product first.'); return; }
    final newLocked = !_isLocked;
    try {
      await Supabase.instance.client.from('delivery_orders').update({
        'is_locked': newLocked,
        'locked_by': newLocked ? ref.read(currentUserProvider)?.id : null,
        'locked_at': newLocked ? DateTime.now().toUtc().toIso8601String() : null,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'DO', newLocked ? 'locked' : 'unlocked', null);
      _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  DoListFilter get _doFilter => DoListFilter(status: _statusFilter, search: _search, supFlow: _doSuperviseFlow, sup: _doSupFilter);

  List<Map<String, dynamic>> get _filteredOrders => _doFilter.apply(_orders);

  int get _doSupPendingCount => _orders.where((o) => o['supervised_at'] == null && o['is_voided'] != true).length;

  Color _statusColor(String s) {
    if (s == 'invoiced') return AppTheme.success;
    if (s == 'cancelled') return AppTheme.danger;
    return Colors.blue;
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(erpModernLookProvider); // rebuild when the Classic / Modern look is switched
    return ErpLookScope(child: _buildScreen(context));
  }

  Widget _buildScreen(BuildContext context) {
    ref.listen<Map<String, dynamic>?>(selectedBranchProvider, (prev, next) {
      if (prev?['id'] != next?['id']) {
        setState(() { _selectedId = null; _detail = {}; _items = []; _soItems = []; _linkedSo = {}; _listLoading = true; });
        _loadList();
      }
    });
    return CollapsibleListPane(
        detailActive: _selectedId != null,
        onBack: () => setState(() { _selectedId = null; }),
        listChild: Column(children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(children: [
                Row(children: [
                  const Text('Delivery Orders', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
                  const Spacer(),
                  const ErpLookGear(),
                  IconButton(icon: const Icon(Icons.add_circle, color: AppTheme.primary, size: 24), onPressed: _createNew, tooltip: 'New DO'),
                ]),
                const SizedBox(height: 8),
                TextField(
                  decoration: const InputDecoration(hintText: 'Search DO/SO/customer...', prefixIcon: Icon(Icons.search, size: 16), isDense: true, contentPadding: EdgeInsets.symmetric(vertical: 8)),
                  onChanged: (v) {
                    setState(() => _search = v);
                    _searchDebounce?.cancel();
                    _searchDebounce = Timer(const Duration(milliseconds: 350), () { if (mounted) _loadList(); });
                  },
                ),
                const SizedBox(height: 8),
                // Status pills with their numbers, as on the PO / GRN / PI lists. The number is
                // exactly what the list shows when the pill is tapped. Saved and Partial are
                // the DOs still waiting for their invoice.
                Align(
                  alignment: Alignment.centerLeft,
                  child: Wrap(spacing: 5, runSpacing: 6, children: [
                    for (final p in [
                      ('all', 'All', false),
                      ('draft', 'Draft', false),
                      ('saved', 'Invoice pending', true),
                      ('partially_delivered', 'Partial', true),
                      ('invoiced', 'Sent for Invoice', false),
                      ('voided', 'Voided', false),
                      if (_isAdmin) ('review', 'Flagged for review', true),
                    ])
                      VoucherFilterPill(
                        label: p.$2,
                        value: p.$1,
                        current: _statusFilter,
                        count: _doFilter.countFor(_orders, p.$1),
                        urgent: p.$3,
                        onTap: (v) => setState(() => _statusFilter = v),
                      ),
                  ]),
                ),
                if (_doSuperviseFlow && _canSupervise) ...[
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Wrap(spacing: 5, runSpacing: 6, children: [
                      VoucherFilterPill(label: 'All', value: 'all', current: _doSupFilter, onTap: (v) => setState(() => _doSupFilter = v)),
                      VoucherFilterPill(label: 'Supervised', value: 'yes', current: _doSupFilter, onTap: (v) => setState(() => _doSupFilter = v)),
                      VoucherFilterPill(label: 'Supervision pending', value: 'no', current: _doSupFilter, count: _doSupPendingCount, urgent: true, onTap: (v) => setState(() => _doSupFilter = v)),
                    ]),
                  ),
                  if (_doSupPendingCount > 0) ...[
                    const SizedBox(height: 8),
                    SizedBox(width: double.infinity, child: OutlinedButton.icon(
                      onPressed: _doSuperviseBusy ? null : _bulkSuperviseDo,
                      icon: _doSuperviseBusy
                          ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.done_all, size: 16),
                      label: Text('Supervise all pending ($_doSupPendingCount)',
                          style: const TextStyle(fontSize: 12)),
                    )),
                  ],
                ],
              ]),
            ),
            const Divider(height: 1),
            Expanded(
              child: _listLoading
                  ? const Center(child: BrandSpinner())
                  : _filteredOrders.isEmpty
                      ? const Center(child: BranchEmptyHint('No DOs', style: TextStyle(color: AppTheme.textSecondary, fontSize: 13)))
                      : VoucherSortedList(items: _filteredOrders, voidedLast: true, builder: (vsRows) => ListView.separated(
                          itemCount: vsRows.length,
                          separatorBuilder: (_, __) => ErpLook.listDivider(),
                          itemBuilder: (_, i) {
                            final o = vsRows[i];
                            final isSelected = o['id'] == _selectedId;
                            final status = o['status'] as String? ?? 'saved';
                            return InkWell(
                              onTap: () => _loadDetail(o['id'] as String),
                              child: Container(
                                color: ErpLook.modern ? null : (isSelected ? AppTheme.primary.withOpacity(0.06) : null),
                                decoration: ErpLook.rowDecoration(isSelected),
                                margin: ErpLook.rowMargin(),
                                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                  Row(children: [
                                    Text(o['voucher_number'] as String? ?? '-',
                                        style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13,
                                            color: o['is_voided'] == true ? AppTheme.textSecondary : (isSelected ? AppTheme.primary : Colors.black87),
                                            decoration: o['is_voided'] == true ? TextDecoration.lineThrough : null,
                                            decorationColor: AppTheme.danger, decorationThickness: 2)),
                                    const Spacer(),
                                    if (_doSuperviseFlow && _canSupervise && o['supervised_at'] == null && o['is_voided'] != true) ...[
                                      const Tooltip(message: 'Awaiting supervision', child: Icon(Icons.verified_user_outlined, size: 14, color: Colors.orange)),
                                      const SizedBox(width: 4),
                                    ],
                                    if (o['is_voided'] == true)
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                        decoration: BoxDecoration(color: AppTheme.danger.withOpacity(0.1), borderRadius: BorderRadius.circular(4)),
                                        child: const Text('Voided', style: TextStyle(color: AppTheme.danger, fontSize: 10, fontWeight: FontWeight.w700)),
                                      )
                                    else
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                        decoration: BoxDecoration(color: _statusColor(status).withOpacity(0.1), borderRadius: BorderRadius.circular(ErpLook.pill(4))),
                                        child: Text(DoListFilter.label(o), style: TextStyle(color: DoListFilter.isDraft(o) ? AppTheme.textSecondary : _statusColor(status), fontSize: 10, fontWeight: FontWeight.w600)),
                                      ),
                                  ]),
                                  Text('SO: ${o['sales_orders']?['voucher_number'] ?? '-'}', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                                  Text(o['customers']?['shop_name'] as String? ?? 'Walk-in', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                                ]),
                              ),
                            );
                          })),
            ),
          ]),
        detailChild: _selectedId == null
            ? Center(child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                Icon(Icons.local_shipping_outlined, size: 48, color: AppTheme.border),
                const SizedBox(height: 12),
                const Text('Select a Delivery Order or create new', style: TextStyle(color: AppTheme.textSecondary)),
                const SizedBox(height: 16),
                ElevatedButton.icon(onPressed: _createNew, icon: const Icon(Icons.add, size: 16), label: const Text('New Delivery Order')),
              ]))
            : _detailLoading
                ? const Center(child: BrandSpinner())
                : _buildDetail(),
    );
  }

  Widget _overrideBanner() {
    final first = _overrides.first;
    final types = _overrides.map((o) => o['issue_type'] == 'aging' ? 'aging' : 'credit limit').toSet().join(' and ');
    final who = (first['overridden_by_name'] as String?) ?? 'a user';
    final at = DateTime.tryParse('${first['overridden_at']}')?.toLocal();
    final when = at == null ? '' : ' on ${DateFormat('d MMM, h:mm a').format(at)}';
    final note = ((first['reason_note'] as String?) ?? '').trim();
    final reason = '${first['reason_code']}${note.isEmpty ? '' : ' ($note)'}';
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(color: AppTheme.warning.withOpacity(0.12), borderRadius: BorderRadius.circular(8)),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Icon(Icons.shield_outlined, size: 16, color: Color(0xFF92400E)),
        const SizedBox(width: 8),
        Expanded(
          child: Text('Created over a $types alert, overridden by $who$when. Reason: $reason.',
              style: const TextStyle(fontSize: 12.5, color: Color(0xFF92400E))),
        ),
      ]),
    );
  }

  Widget _buildDetail() => ErpLook.page(_buildDetailBody());

  Widget _buildDetailBody() {
    final status = _detail['status'] as String? ?? 'saved';
    final isInvoiced = status == 'invoiced';
    final isVoided = _detail['is_voided'] == true;
    final pendingSoItems = _soItems.where((i) {
      final ordered = (i['quantity'] as num?)?.toDouble() ?? 0;
      final delivered = (i['qty_delivered'] as num?)?.toDouble() ?? 0;
      final existingSoItemIds = _items.map((di) => di['so_item_id'] as String).toSet();
      return !existingSoItemIds.contains(i['id'] as String) && delivered < ordered;
    }).toList();

    String joinNn(List<String?> p) => p.where((s) => s != null && s.trim().isNotEmpty && s != '-').join(' · ');
    final statusChildren = <Widget>[
      if (_deliveryFlow) ...[
        _StatusChip(status: DoListFilter.isDraft(_detail) ? 'Draft' : (status == 'invoiced' ? 'Sent for Invoice' : 'Invoice Pending'),
            color: DoListFilter.isDraft(_detail) ? Colors.blueGrey : (status == 'invoiced' ? AppTheme.success : Colors.orange)),
        if (_detail['delivered_at'] != null) const _StatusChip(status: 'Delivered', color: AppTheme.success),
      ] else
        _StatusChip(status: DoListFilter.label(_detail), color: status == 'invoiced' ? AppTheme.success : Colors.blue),
      if (_isLocked) const _LockedBadge(),
      if ((_detail['collect_amount'] as num?) != null)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(color: AppTheme.success.withOpacity(0.1), borderRadius: BorderRadius.circular(4)),
          child: Text('Collect: Rs. ${(_detail['collect_amount'] as num).toStringAsFixed(0)}',
              style: const TextStyle(color: AppTheme.success, fontSize: 11, fontWeight: FontWeight.w700)),
        ),
      if (isVoided)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(color: AppTheme.danger.withOpacity(0.1), borderRadius: BorderRadius.circular(4)),
          child: const Text('Voided', style: TextStyle(color: AppTheme.danger, fontSize: 11, fontWeight: FontWeight.w700)),
        ),
      if (_doSuperviseFlow && _canSupervise && !isVoided && _detail['supervised_at'] == null)
        const _StatusChip(status: 'Supervision Pending', color: Colors.orange),
    ];
    final actionChildren = <Widget>[
      if (_doSuperviseFlow && _canSupervise && !isVoided) ...[
        if (_detail['supervised_at'] == null)
          OutlinedButton.icon(
            icon: _doSuperviseBusy
                ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.verified_user_outlined, size: 16, color: AppTheme.primary),
            label: const Text('Supervise'),
            style: OutlinedButton.styleFrom(foregroundColor: AppTheme.primary, side: const BorderSide(color: AppTheme.primary)),
            onPressed: _doSuperviseBusy ? null : _superviseDo)
        else
          TextButton.icon(
            icon: const Icon(Icons.verified, size: 16, color: AppTheme.success),
            label: const Text('Supervised', style: TextStyle(color: AppTheme.success)),
            onPressed: _clearDoSupervision),
      ],
      if (!isVoided && !_isLocked && _isSaved && pendingSoItems.isNotEmpty) ...[
        if (_deliveryFlow) _collectToggle(),
        ElevatedButton(onPressed: _saveDeliveryOrder, child: const Text('Approve Delivery Order')),
      ],
      if (!isVoided && !isInvoiced && _items.isNotEmpty)
        ElevatedButton(
          onPressed: _createInvoice,
          style: ElevatedButton.styleFrom(backgroundColor: AppTheme.success),
          child: const Text('Create Invoice'),
        ),
      if (_canEditDate)
        IconButton(icon: const Icon(Icons.edit_calendar_outlined, color: AppTheme.textSecondary), tooltip: 'Edit date', onPressed: _pickDate),
      if (!isVoided && !isInvoiced)
        IconButton(icon: Icon(_isLocked ? Icons.lock_open : Icons.lock_outline, color: _isLocked ? Colors.orange : AppTheme.textSecondary),
            tooltip: _isLocked ? 'Unlock' : 'Lock', onPressed: _toggleLock),
      if (_linkedSiId != null)
        IconButton(icon: const Icon(Icons.receipt_long_outlined, color: AppTheme.primary), tooltip: 'Go to Sales Invoice',
            onPressed: () => _openDoc(context, ref, '/erp/sales-invoices', 'Sales Invoices', _linkedSiId)),
      if (_deliveryFlow && !isVoided && _detail['delivered_at'] == null)
        IconButton(icon: const Icon(Icons.check_circle_outline, color: AppTheme.success), tooltip: 'Mark Delivered (self-pickup / manual)', onPressed: _markDelivered),
      IconButton(
        icon: const Icon(Icons.hourglass_bottom_rounded, color: AppTheme.textSecondary),
        tooltip: 'Customer aging',
        onPressed: () => showCustomerAgingDialog(context, orgId: _orgId ?? '',
            customerId: _detail['customer_id'] as String?,
            customerName: _detail['customers']?['shop_name'] as String? ?? 'Customer'),
      ),
      IconButton(icon: const Icon(Icons.print_outlined, color: AppTheme.textSecondary), tooltip: 'Print / PDF', onPressed: _printDO),
      if (_btOn && _items.isNotEmpty)
        IconButton(icon: const Icon(Icons.qr_code_2_outlined, color: AppTheme.textSecondary), tooltip: 'Serial numbers', onPressed: _doSerials),
      if (_canEditDelivery && !isVoided && _items.isNotEmpty)
        IconButton(icon: const Icon(Icons.edit_note_rounded, color: AppTheme.textSecondary), tooltip: 'Edit delivery (reverse and redo)', onPressed: _editDelivery),
      if (_canDelete && !isVoided)
        IconButton(icon: const Icon(Icons.block, color: AppTheme.danger), tooltip: 'Void', onPressed: _deleteDO),
    ];
    final doHeroDate = _detail['voucher_date'] != null ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : null;
    final doHero = ErpLook.modern
        ? ErpLook.hero(
            kind: 'Delivery Order',
            number: _detail['voucher_number'] as String? ?? '-',
            subtitle: joinNn([_linkedSo['customers']?['shop_name'] as String?, doHeroDate, _detail['branches']?['name'] as String?]),
            steps: [
              ErpFlowStep('Sales Order', _linkedSo['voucher_number'] as String? ?? '', ErpStepState.done,
                  onTap: _detail['so_id'] == null ? null : () => _openDoc(context, ref, '/erp/sales', 'Sales Orders', _detail['so_id'] as String?)),
              ErpFlowStep('Delivery Order', _detail['voucher_number'] as String? ?? '', ErpStepState.current),
              ErpFlowStep('Sales Invoice', _linkedSiId != null ? 'Created' : 'Invoice pending', _linkedSiId != null ? ErpStepState.done : ErpStepState.todo,
                  onTap: _linkedSiId == null ? null : () => _openDoc(context, ref, '/erp/sales-invoices', 'Sales Invoices', _linkedSiId)),
            ],
            bar: [...statusChildren, ...actionChildren],
          )
        : const SizedBox.shrink();

    return Column(children: [
      if (ErpLook.modern) doHero,
      if (_overrides.isNotEmpty) _overrideBanner(),
      // AppBar
      if (!ErpLook.modern) Container(
        padding: EdgeInsets.symmetric(horizontal: MediaQuery.of(context).size.width < 700 ? 14 : 24, vertical: 12),
        decoration: ErpLook.appBar(),
        child: Builder(builder: (context) {
          final mobile = MediaQuery.of(context).size.width < 700;
          final titleBlock = Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            ErpLook.classicOnly(Text(_detail['voucher_number'] as String? ?? '-', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800))),
            ErpLook.classicOnly(const Text('Delivery Order', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
          ]);
          if (mobile) {
            return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              titleBlock,
              if (statusChildren.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(spacing: 6, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: statusChildren),
              ],
              const SizedBox(height: 8),
              Wrap(spacing: 4, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: actionChildren),
            ]);
          }
          return Row(children: [
            titleBlock,
            const SizedBox(width: 12),
            Wrap(spacing: 6, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: statusChildren),
            const Spacer(),
            Wrap(spacing: 4, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: actionChildren),
          ]);
        }),
      ),

      Expanded(
        child: SingleChildScrollView(
          padding: EdgeInsets.all(context.isMobile ? 12 : 24),
          child: ErpLook.columns(children: [
            if (_detail['is_voided'] == true && _detail['void_reason'] != null) _voidReviewBanner(),
            // Linked SO info
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: AppTheme.primary.withOpacity(0.04),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: AppTheme.primary.withOpacity(0.2)),
              ),
              child: Wrap(spacing: 14, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
                Row(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.link, size: 16, color: AppTheme.primary),
                  const SizedBox(width: 8),
                  const Text('Sales Order: ', style: TextStyle(fontSize: 13, color: AppTheme.textSecondary)),
                  Text(_linkedSo['voucher_number'] as String? ?? '-', style: const TextStyle(fontWeight: FontWeight.w700, color: AppTheme.primary)),
                ]),
                Text(_linkedSo['customers']?['shop_name'] as String? ?? 'Walk-in', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                if (_linkedSo['voucher_date'] != null)
                  Text(DateFormat('d MMM yyyy').format(DateTime.parse(_linkedSo['voucher_date'] as String)),
                      style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                _StatusChip(
                  status: (_linkedSo['status'] as String? ?? '').replaceAll('_', ' '),
                  color: _statusColor(_linkedSo['status'] as String? ?? ''),
                ),
              ]),
            ),
            if (_soSchemes.isNotEmpty) ...[
              const SizedBox(height: 12),
              SchemesBanner(title: 'Schemes on the Sales Order', rows: _soSchemes),
            ],

            const SizedBox(height: 12),

            // DO header
            Container(
              padding: const EdgeInsets.all(16),
              decoration: ErpLook.card(),
              child: Row(children: [
                Expanded(child: _InfoRow(label: 'DO No.', value: _detail['voucher_number'] as String? ?? '-')),
                const SizedBox(width: 16),
                Expanded(child: _InfoRow(label: 'Date', value: _detail['voucher_date'] != null
                    ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : '-')),
                const SizedBox(width: 16),
                Expanded(child: _InfoRow(label: 'Branch', value: _detail['branches']?['name'] as String? ?? '-')),
              ]),
            ),

            if (_detail['id'] != null) ...[
              const SizedBox(height: 10),
              _vehicleSection(),
              const SizedBox(height: 10),
              Text('REMARKS', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.textSecondary, letterSpacing: 0.5)),
              const SizedBox(height: 4),
              RemarksField(
                key: ValueKey('do-remarks-${_detail['id']}'),
                orgId: _orgId ?? '',
                initial: _detail['remarks'] as String? ?? '',
                enabled: !_isLocked && !(_detail['is_voided'] as bool? ?? false),
                hint: 'Remarks (carried from the order; saved as you type, copied to the Invoice)',
                onChanged: (v) => _detail['remarks'] = v,
                onSave: (t) async {
                  final id = _detail['id'];
                  final db = Supabase.instance.client;
                  await db.from('delivery_orders').update({'remarks': t}).eq('id', id);
                  _detail['remarks'] = t;
                  try { await db.from('sales_invoices').update({'remarks': t}).eq('do_id', id).eq('is_locked', false); } catch (_) {}
                },
              ),
            ],
            const SizedBox(height: 16),

            // Delivered items
            if (_items.isNotEmpty) ...[
              const Text('Delivered Items', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14)),
              const SizedBox(height: 8),
              Container(
                decoration: ErpLook.card(),
                child: Column(children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                    decoration: ErpLook.tableHead(),
                    child: Row(children: [
                      Expanded(flex: 4, child: Text(ErpLook.cap('Product'), style: ErpLook.th())),
                      Expanded(flex: 1, child: Text(ErpLook.cap('UOM'), style: ErpLook.th())),
                      if (_showPackQty) Expanded(flex: 2, child: Text(ErpLook.cap('Pack Qty'), style: ErpLook.th())),
                      if (_showPackUnit) Expanded(flex: 2, child: Text(ErpLook.cap('Pack Unit'), style: ErpLook.th())),
                      if (_showPackSize) Expanded(flex: 2, child: Text(ErpLook.cap('Pack Size'), style: ErpLook.th())),
                      Expanded(flex: 2, child: Text(ErpLook.cap('SO Qty'), style: ErpLook.th())),
                      Expanded(flex: 2, child: Text(ErpLook.cap('Available'), style: ErpLook.th())),
                      Expanded(flex: 2, child: Text(ErpLook.cap('Delivered'), style: ErpLook.th())),
                    ]),
                  ),
                  const Divider(height: 1),
                  ..._items.map((item) => Column(children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                      child: Row(children: [
                        Expanded(flex: 4, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Row(children: [
                            Flexible(child: Text(item['products']?['name'] as String? ?? '', style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13))),
                            if (item['is_foc'] == true) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                decoration: BoxDecoration(color: Colors.teal.withOpacity(0.12), borderRadius: BorderRadius.circular(3)),
                                child: const Text('FOC', style: TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: Colors.teal)),
                              ),
                            ],
                          ]),
                          if (item['products']?['sku'] != null) Text(item['products']['sku'] as String, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                        ])),
                        Expanded(flex: 1, child: Text(item['uoms']?['abbreviation'] as String? ?? '-', style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13))),
                        if (_showPackQty) Expanded(flex: 2, child: Text(_packQtyText(item['product_id'], item['qty_delivered'] as num?), style: const TextStyle(color: AppTheme.textSecondary))),
                        if (_showPackUnit) Expanded(flex: 2, child: Text(_packUnitText(item['product_id']), style: const TextStyle(color: AppTheme.textSecondary))),
                        if (_showPackSize) Expanded(flex: 2, child: Text(_packSizeText(item['product_id']), style: const TextStyle(color: AppTheme.textSecondary))),
                        Expanded(flex: 2, child: Text(item['qty_ordered'] != null ? _n4(item['qty_ordered'] as num) : '-', style: const TextStyle(fontWeight: FontWeight.w600))),
                        Expanded(flex: 2, child: Text(item['qty_available'] != null ? _n4(item['qty_available'] as num) : '-',
                            style: TextStyle(color: ((item['qty_available'] as num?)?.toDouble() ?? 0) > 0 ? AppTheme.success : AppTheme.danger, fontWeight: FontWeight.w600))),
                        Expanded(flex: 2, child: Text(item['qty_delivered'] != null ? _n4(item['qty_delivered'] as num) : '-',
                            style: const TextStyle(fontWeight: FontWeight.w700, color: AppTheme.primary))),
                      ]),
                    ),
                    const Divider(height: 1),
                  ])),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                    decoration: ErpLook.footRow(),
                    child: Row(children: [
                      Expanded(flex: 9 + _packExtraFlex, child: const Text('Total Delivered', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12))),
                      Expanded(flex: 2, child: Builder(builder: (_) {
                        final t = _items.fold<double>(0, (s, it) => s + ((it['qty_delivered'] as num?)?.toDouble() ?? 0));
                        return Text(_n4(t),
                            style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: AppTheme.primary));
                      })),
                    ]),
                  ),
                ]),
              ),
              const SizedBox(height: 16),
            ],

            // Pending SO items for delivery entry
            if (!_isLocked && _isSaved && pendingSoItems.isNotEmpty) ...[
              Row(children: [
                const Text('Add Delivery from SO', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14)),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(color: Colors.orange.withOpacity(0.1), borderRadius: BorderRadius.circular(4)),
                  child: Text('${pendingSoItems.length} pending', style: const TextStyle(color: Colors.orange, fontSize: 11, fontWeight: FontWeight.w600)),
                ),
                const Spacer(),
                _scanMode
                    ? OutlinedButton.icon(
                        onPressed: _toggleScanMode,
                        icon: const Icon(Icons.keyboard_alt_outlined, size: 16),
                        label: const Text('Stop scanning'))
                    : OutlinedButton.icon(
                        onPressed: _toggleScanMode,
                        icon: const Icon(Icons.qr_code_scanner, size: 16),
                        label: const Text('Scan items')),
              ]),
              const SizedBox(height: 8),
              if (_scanMode) ...[
                ScanBar(
                  key: _doScanKey,
                  onScan: _onDoScan,
                  showQty: false,
                  camera: true,
                  strongFeedback: true,
                  hint: 'Scan an item or a carton label (or type its code + Enter) — then type the quantity, or keep scanning',
                ),
                const SizedBox(height: 8),
                CartonScanPanel(controller: _cartons),
                Builder(builder: (_) {
                  double done = 0, total = 0;
                  for (final it in pendingSoItems) {
                    final p = _pendingOf(it);
                    total += p;
                    final q = _qtyOf(it['id'] as String);
                    done += q > p ? p : q;
                  }
                  return Row(children: [
                    Text('Counted ${_n4(done)} / ${_n4(total)}', style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
                    const SizedBox(width: 10),
                    Expanded(child: ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(value: total <= 0 ? 0 : (done / total).clamp(0, 1).toDouble(), minHeight: 7,
                          backgroundColor: const Color(0xFFE2E8F0), color: AppTheme.success),
                    )),
                    const SizedBox(width: 10),
                    const Text('Save stays manual', style: TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
                  ]);
                }),
                const SizedBox(height: 8),
              ],
              Container(
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.orange.withOpacity(0.3))),
                child: Column(children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                    decoration: BoxDecoration(color: Colors.orange.withOpacity(0.05), borderRadius: const BorderRadius.vertical(top: Radius.circular(8))),
                    child: Row(children: [
                      Expanded(flex: 4, child: Text(ErpLook.cap('Product'), style: ErpLook.th())),
                      Expanded(flex: 1, child: Text(ErpLook.cap('UOM'), style: ErpLook.th())),
                      if (_showPackQty) Expanded(flex: 2, child: Text(ErpLook.cap('Pack Qty'), style: ErpLook.th())),
                      if (_showPackUnit) Expanded(flex: 2, child: Text(ErpLook.cap('Pack Unit'), style: ErpLook.th())),
                      if (_showPackSize) Expanded(flex: 2, child: Text(ErpLook.cap('Pack Size'), style: ErpLook.th())),
                      Expanded(flex: 2, child: Text(ErpLook.cap('Pending'), style: ErpLook.th())),
                      Expanded(flex: 2, child: Text(ErpLook.cap('Available'), style: ErpLook.th())),
                      Expanded(flex: 2, child: Text('Deliver Qty *', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12, color: AppTheme.primary))),
                    ]),
                  ),
                  const Divider(height: 1),
                  ...pendingSoItems.map((item) {
                    final ordered = (item['quantity'] as num?)?.toDouble() ?? 0;
                    final delivered = (item['qty_delivered'] as num?)?.toDouble() ?? 0;
                    final pending = ordered - delivered;
                    final available = _stockByProduct[item['product_id'] as String] ?? 0;
                    // Normal + FOC lines of one product share the same stock: compare against all of them.
                    final totalPending = pendingSoItems
                        .where((o) => o['product_id'] == item['product_id'])
                        .fold<double>(0, (a, o) => a + (((o['quantity'] as num?)?.toDouble() ?? 0) - ((o['qty_delivered'] as num?)?.toDouble() ?? 0)));
                    final ctrl = _deliverQtyCtrl[item['id'] as String];
                    final justScanned = _scanMode && _lastScannedSoItem == item['id'];
                    final full = _scanMode && ctrl != null && (double.tryParse(ctrl.text) ?? 0) >= pending && pending > 0;
                    return Column(children: [
                      Container(
                        color: justScanned ? const Color(0xFFECFDF5) : null,
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                        child: Row(children: [
                          Expanded(flex: 4, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Row(children: [
                              Flexible(child: Text(item['products']?['name'] as String? ?? '', style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13))),
                              if (item['is_foc'] == true) ...[
                                const SizedBox(width: 6),
                                Container(
                                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                decoration: BoxDecoration(color: Colors.teal.withOpacity(0.12), borderRadius: BorderRadius.circular(3)),
                                child: const Text('FOC', style: TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: Colors.teal)),
                              ),
                              ],
                              if (full) ...[
                                const SizedBox(width: 6),
                                const Icon(Icons.check_circle, size: 14, color: AppTheme.success),
                              ],
                            ]),
                            if (item['products']?['sku'] != null) Text(item['products']['sku'] as String, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                            if (_scanMode && '${item['products']?['barcode'] ?? ''}'.trim().isEmpty)
                              const Text('No barcode — type the quantity', style: TextStyle(fontSize: 10.5, color: AppTheme.textSecondary)),
                          ])),
                          Expanded(flex: 1, child: Text(item['uoms']?['abbreviation'] as String? ?? '-', style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13))),
                          if (_showPackQty) Expanded(flex: 2, child: Text(_packQtyText(item['product_id'], double.tryParse(ctrl?.text.trim() ?? '')), style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13))),
                          if (_showPackUnit) Expanded(flex: 2, child: Text(_packUnitText(item['product_id']), style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13))),
                          if (_showPackSize) Expanded(flex: 2, child: Text(_packSizeText(item['product_id']), style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13))),
                          Expanded(flex: 2, child: Text(_n4(pending), style: const TextStyle(color: Colors.orange, fontWeight: FontWeight.w600))),
                          Expanded(flex: 2, child: Text(_n4(available),
                              style: TextStyle(color: available >= totalPending ? AppTheme.success : AppTheme.danger, fontWeight: FontWeight.w600))),
                          Expanded(flex: 2, child: ctrl != null ? SizedBox(height: 32, child: Focus(
                            onFocusChange: (has) {
                              if (has) _scannedBefore[item['id'] as String] = double.tryParse(ctrl.text) ?? 0;
                            },
                            child: TextField(
                              controller: ctrl,
                              focusNode: _focusFor(item['id'] as String),
                              decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6), border: OutlineInputBorder()),
                              keyboardType: const TextInputType.numberWithOptions(decimal: true),
                              onChanged: (_) => setState(() {}),
                              onSubmitted: _scanMode ? (v) => _onQtySubmitted(item, v) : null,
                            ),
                          )) : const SizedBox.shrink()),
                        ]),
                      ),
                      const Divider(height: 1),
                    ]);
                  }),
                  // Realtime total of quantities being entered
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                    decoration: BoxDecoration(color: Colors.orange.withOpacity(0.06)),
                    child: Row(children: [
                      Expanded(flex: 9 + _packExtraFlex, child: const Text('Total to Deliver', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12))),
                      Expanded(flex: 2, child: Builder(builder: (_) {
                        double t = 0;
                        for (final it in pendingSoItems) {
                          t += double.tryParse(_deliverQtyCtrl[it['id'] as String]?.text ?? '') ?? 0;
                        }
                        return Text(_n4(t),
                            style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: AppTheme.primary));
                      })),
                    ]),
                  ),
                ]),
              ),
            ],

            const ErpSideBreak(),
            const SizedBox(height: 16),
            _VoucherInfoStrip(
              salesperson: _meta.salespersonName,
              salespersonDiagnostic: _meta.diagnostic,
              customerAddress: _linkedSo['customers']?['address'] as String?,
              customerContact: _linkedSo['customers']?['contact_person'] as String?,
              customerPhone: _linkedSo['customers']?['phone'] as String?,
              preparedBy: _meta.preparedBy,
              createdAt: _detail['created_at'] != null
                  ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(_detail['created_at'] as String).toLocal())
                  : null,
            ),
            const SizedBox(height: 16),
            // Supervision flow (non-blocking): support documents, like GRNs.
            // Attach any time (unless voided); removing stops once supervised.
            if (_doSuperviseFlow) ...[
              VoucherDocsPanel(
                voucherType: 'DO',
                voucherId: _detail['id'] as String,
                voucherNumber: _detail['voucher_number'] as String? ?? '',
                bucket: 'si-documents',
                orgId: _orgId ?? '',
                userId: ref.read(currentUserProvider)?.id,
                canWrite: !(_detail['is_voided'] as bool? ?? false),
                canRemove: !(_detail['is_voided'] as bool? ?? false) && _detail['supervised_at'] == null,
                onAudit: (action, fileName) => _logAudit(_detail['id'] as String, 'DO', action, fileName),
              ),
              const SizedBox(height: 12),
            ],
            VoucherRemarksPanel(
              voucherType: 'DO',
              voucherId: _detail['id'] as String,
              orgId: _orgId ?? '',
              userId: ref.read(currentUserProvider)?.id,
              userName: ref.read(currentUserProvider)?.name,
              trackReads: true,
              onRead: () => ref.invalidate(doRemarkPendingProvider),
            ),
            const SizedBox(height: 16),
            _AuditTrailList(voucherId: _detail['id'] as String, voucherType: 'DO'),
          ]),
        ),
      ),
    ]);
  }
}

// ─── Sales Invoices (Master-Detail) ──────────────────────────────────────────

class ErpSalesInvoicesScreen extends ConsumerStatefulWidget {
  const ErpSalesInvoicesScreen({super.key, this.focusId});
  final String? focusId;
  @override
  ConsumerState<ErpSalesInvoicesScreen> createState() => _ErpSalesInvoicesScreenState();
}

class _ErpSalesInvoicesScreenState extends ConsumerState<ErpSalesInvoicesScreen> {
  List<Map<String, dynamic>> _invoices = [];
  // Invoices the last search found through their remarks (own Remarks field or
  // the Internal Remarks thread). They stay in the list even though their
  // number/customer don't contain the search text.
  Set<String> _remarkHitIds = {};
  String? _selectedId;
  Map<String, dynamic> _detail = {};
  List<Map<String, dynamic>> _items = [];
  VoucherMeta _meta = VoucherMeta();
  bool _listLoading = true;
  bool _detailLoading = false;
  bool _datesEditable = false;
  bool _reviewFlow = false; // org.doc_review_flow_si: support docs + admin review
  bool _superviseFlow = false; // org.si_supervise_flow: non-blocking admin supervise mark
  bool _superviseBusy = false;
  final Set<String> _supSelected = {}; // invoice ids ticked for selected-bulk supervise
  Timer? _searchDebounce;
  String _search = '';
  String _siStatusFilter = 'all'; // all | draft | under_review | rejected | posted | voided
  String _siSupFilter = 'all'; // supervision filter: all | yes | no (only when supervise flow on)
  bool _canSupervise = false; // admin/master admin, or listed in org.si_supervisor_users
  final Map<String, TextEditingController> _discountCtrl = {};
  final Map<String, TextEditingController> _priceCtrl = {};
  bool _priceEditable = false; // org.si_price_editable
  // Per-customer price list linkage (Customer 360 → Price List tab toggle).
  // When the current invoice's customer has "use on invoice" on, adding a
  // product whose SKU is in their price list auto-fills the agreed price.
  bool _custUsePriceList = false;
  Map<String, double> _custPriceMap = {}; // product_id -> agreed price
  bool _schemesEnabled = false; // org.schemes_enabled — slab-discount schemes on the SI
  // Incentive tags/summary show only while an Incentive Program is live (active, within its dates), or a line on this invoice is already tagged.
  bool _hasLiveProgram = false;
  bool get _showIncentive => _hasLiveProgram || _items.any((i) => i['incentive_excluded'] == true);
  Future<void> _loadLiveProgram() async {
    try {
      final orgId = ref.read(currentUserProvider)?.orgId;
      if (orgId == null) return;
      final r = await Supabase.instance.client.from('incentive_schemes').select('valid_from, valid_to')
          .eq('org_id', orgId).eq('is_active', true);
      final today = DateTime.now();
      final d0 = DateTime(today.year, today.month, today.day);
      bool live = false;
      for (final x in r as List) {
        final f = x['valid_from'] != null ? DateTime.tryParse('${x['valid_from']}') : null;
        final t = x['valid_to'] != null ? DateTime.tryParse('${x['valid_to']}') : null;
        if ((f == null || !d0.isBefore(DateTime(f.year, f.month, f.day))) && (t == null || !d0.isAfter(DateTime(t.year, t.month, t.day)))) { live = true; break; }
      }
      if (mounted && live != _hasLiveProgram) setState(() => _hasLiveProgram = live);
    } catch (_) {}
  }
  bool _schemeBusy = false;
  List<Map<String, dynamic>> _appliedSchemes = []; // scheme_redemptions on this SI
  List<Map<String, dynamic>> _soSchemes = []; // schemes applied on the Sales Order this invoice came from
  final TextEditingController _remarksCtrl = TextEditingController();
  PackInfo _pack = PackInfo.none; // branch's optional Master Pack columns (org.si_print_cols)

  @override
  void initState() {
    super.initState();
    _loadList();
    if (widget.focusId != null) _loadDetail(widget.focusId!);
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    for (final c in _discountCtrl.values) {
      c.dispose();
    }
    for (final c in _priceCtrl.values) {
      c.dispose();
    }
    _remarksCtrl.dispose();
    super.dispose();
  }

  String? get _branchId => ref.read(selectedBranchProvider)?['id'] as String?;
  String? get _orgId => ref.read(currentUserProvider)?.orgId;

  Future<void> _loadList() async {
    final orgId = _orgId; final branchId = _branchId; if (orgId == null) return;
    const cols = '*, customers(shop_name), sales_orders(voucher_number), delivery_orders(voucher_number)';
    try {
      final client = Supabase.instance.client;
      final s = sanitizeSearch(_search);
      // Both config groups in ONE round-trip, fetched in parallel with the list.
      final cfgFuture = client.from('app_config').select('key,value').eq('org_id', orgId)
          .inFilter('key', ['org.doc_review_flow_si', 'org.si_supervise_flow', 'org.si_supervisor_users']);
      List<Map<String, dynamic>> out;
      final remarkHits = <String>{};
      if (s.isEmpty) {
        var q = client.from('sales_invoices').select(cols).eq('org_id', orgId);
        if (branchId != null) q = q.eq('branch_id', branchId);
        final res = await q.order('created_at', ascending: false).limit(kSalesRecentCap);
        out = List<Map<String, dynamic>>.from(res);
      } else {
        // Search by SI number, parent SO number, customer or remarks — across the table.
        final custIds = await matchCustomerIds(orgId, s);
        final soIds = await matchSalesOrderIds(orgId, s);
        final rmkIds = await matchVoucherIdsByRemark(orgId, 'SI', s);
        final futures = <Future<dynamic>>[];
        var byNum = client.from('sales_invoices').select(cols).eq('org_id', orgId);
        if (branchId != null) byNum = byNum.eq('branch_id', branchId);
        futures.add(byNum.ilike('voucher_number', '%$s%').order('created_at', ascending: false).limit(kSalesRecentCap));
        if (custIds.isNotEmpty) {
          var b = client.from('sales_invoices').select(cols).eq('org_id', orgId);
          if (branchId != null) b = b.eq('branch_id', branchId);
          futures.add(b.inFilter('customer_id', custIds).order('created_at', ascending: false).limit(kSalesRecentCap));
        }
        if (soIds.isNotEmpty) {
          var b = client.from('sales_invoices').select(cols).eq('org_id', orgId);
          if (branchId != null) b = b.eq('branch_id', branchId);
          futures.add(b.inFilter('so_id', soIds).order('created_at', ascending: false).limit(kSalesRecentCap));
        }
        // Remarks: the invoice's own Remarks field and the Internal Remarks thread.
        final remarkFrom = futures.length;
        var byRmk = client.from('sales_invoices').select(cols).eq('org_id', orgId);
        if (branchId != null) byRmk = byRmk.eq('branch_id', branchId);
        futures.add(byRmk.ilike('remarks', '%$s%').order('created_at', ascending: false).limit(kSalesRecentCap));
        if (rmkIds.isNotEmpty) {
          var b = client.from('sales_invoices').select(cols).eq('org_id', orgId);
          if (branchId != null) b = b.eq('branch_id', branchId);
          futures.add(b.inFilter('id', rmkIds).order('created_at', ascending: false).limit(kSalesRecentCap));
        }
        final results = await Future.wait(futures);
        for (var i = remarkFrom; i < results.length; i++) {
          for (final r in results[i] as List) { remarkHits.add(r['id'] as String); }
        }
        out = mergeVouchersById([for (final r in results) r as List]);
      }
      bool reviewFlow = _reviewFlow; bool superviseFlow = _superviseFlow; bool canSup = _canSupervise;
      try {
        final cfg = await cfgFuture;
        final m = {for (final r in cfg as List) r['key'] as String: (r['value'] as String? ?? '')};
        reviewFlow = m['org.doc_review_flow_si'] == 'true';
        superviseFlow = m['org.si_supervise_flow'] == 'true';
        final uid = ref.read(currentUserProvider)?.id;
        final extraIds = (m['org.si_supervisor_users'] ?? '')
            .split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
        canSup = _isAdmin || (uid != null && extraIds.contains(uid));
      } catch (_) {}
      if (!mounted) return;
      setState(() { _invoices = out; _remarkHitIds = remarkHits; _reviewFlow = reviewFlow; _superviseFlow = superviseFlow; _canSupervise = canSup; _listLoading = false; });
    } catch (_) { if (mounted) setState(() => _listLoading = false); }
  }

  /// Load the current invoice customer's price-list preference + agreed prices
  /// (Customer 360 → Price List tab toggle). Best-effort: no-ops if the customer
  /// opted out or the price-list tables predate the migrations.
  Future<void> _loadCustomerPricing(String? custId) async {
    _custUsePriceList = false;
    _custPriceMap = {};
    final orgId = _orgId;
    if (custId == null || orgId == null) return;
    try {
      final client = Supabase.instance.client;
      final pref = await client.from('customer_price_prefs')
          .select('use_on_invoice').eq('org_id', orgId).eq('customer_id', custId).maybeSingle();
      _custUsePriceList = (pref?['use_on_invoice'] as bool?) ?? false;
      if (_custUsePriceList) {
        final rows = await client.from('customer_price_list')
            .select('product_id, price').eq('org_id', orgId).eq('customer_id', custId);
        final m = <String, double>{};
        for (final r in rows) {
          m[r['product_id'] as String] = (r['price'] as num?)?.toDouble() ?? 0;
        }
        _custPriceMap = m;
      }
    } catch (_) {/* price-list tables may predate migrations 263/266 */}
  }

  Future<void> _loadDetail(String id) async {
    setState(() { _detailLoading = true; _selectedId = id; });
    try {
      final client = Supabase.instance.client;
      final orgId = _orgId ?? '';
      // Fire the independent reads concurrently. All org config in ONE query;
      // schemes tolerant so they never fail the open.
      final invF = client.from('sales_invoices')
          .select('*, customers(shop_name, code, address, contact_person, phone), sales_orders(voucher_number, remarks, customer_id, customers(shop_name, code, address, contact_person, phone)), delivery_orders(voucher_number), branches(name)')
          .eq('id', id).single();
      final itemsF = client.from('sales_invoice_items')
          .select('*, products(name, sku), uoms(abbreviation)').eq('invoice_id', id);
      final Future<dynamic> cfgF = client.from('app_config').select('key,value').eq('org_id', orgId)
          .inFilter('key', ['org.voucher_dates_editable', 'org.doc_review_flow_si', 'org.si_supervise_flow', 'org.si_supervisor_users', 'org.si_price_editable', 'org.schemes_enabled'])
          .then<dynamic>((v) => v).catchError((_) => const <dynamic>[]);
      final Future<dynamic> schF = client.from('scheme_redemptions')
          .select('scheme_name, benefit_type, meta')
          .eq('voucher_id', id).eq('voucher_type', 'SI').order('applied_at', ascending: true)
          .then<dynamic>((v) => v).catchError((_) => const <dynamic>[]);

      final core = await Future.wait<dynamic>([invF, itemsF]);
      final inv = core[0] as Map<String, dynamic>;
      final items = LineOrder.byEntry(List<Map<String, dynamic>>.from(core[1] as List)); // created from the DO in its order
      final packInfo = await PackInfo.load(orgId: _orgId, branchId: inv['branch_id'] as String?, cfgKey: 'org.si_print_cols',
          productIds: [for (final it in items) it['product_id']]);
      // Resolve customer id (direct on SI or via SO)
      final custId = (inv['customer_id'] as String?) ?? (inv['sales_orders']?['customer_id'] as String?);
      // Pull the customer's agreed price list (if opted in) so any UNPRICED
      // line auto-fills from it. The value stays editable on the invoice.
      await _loadCustomerPricing(custId);
      _discountCtrl.clear();
      _priceCtrl.clear();
      for (final item in items) {
        _discountCtrl[item['id'] as String] = TextEditingController(text: _plain4(item['discount'] as num?));
        var unitPrice = (item['unit_price'] as num?)?.toDouble() ?? 0;
        final pid = item['product_id'] as String?;
        if (_custUsePriceList && unitPrice == 0 && item['is_foc'] != true &&
            pid != null && _custPriceMap.containsKey(pid)) {
          unitPrice = _custPriceMap[pid]!;
          item['unit_price'] = unitPrice; // reflect in totals + saves
        }
        _priceCtrl[item['id'] as String] = TextEditingController(text: _plain4(unitPrice));
      }
      final meta = await VoucherMeta.fetch(
        orgId: orgId,
        customerId: custId,
        createdById: inv['created_by'] as String?,
      );
      bool datesEd = false;
      bool reviewFlow = _reviewFlow;
      bool superviseFlow = _superviseFlow; bool canSup = _canSupervise;
      bool priceEditable = _priceEditable; bool schemesOn = _schemesEnabled;
      try {
        final m = {for (final r in (await cfgF) as List) r['key'] as String: (r['value'] as String? ?? '')};
        datesEd = m['org.voucher_dates_editable'] == 'true';
        reviewFlow = m['org.doc_review_flow_si'] == 'true';
        superviseFlow = m['org.si_supervise_flow'] == 'true';
        if (m.containsKey('org.si_price_editable')) priceEditable = m['org.si_price_editable'] == 'true';
        if (m.containsKey('org.schemes_enabled')) schemesOn = m['org.schemes_enabled'] == 'true';
        final uid2 = ref.read(currentUserProvider)?.id;
        final extraIds2 = (m['org.si_supervisor_users'] ?? '')
            .split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
        canSup = _isAdmin || (uid2 != null && extraIds2.contains(uid2));
      } catch (_) {}
      final appliedSchemes = List<Map<String, dynamic>>.from((await schF) as List);
      List<Map<String, dynamic>> soSchemes = [];
      final soIdForSchemes = inv['so_id'] as String?;
      if (soIdForSchemes != null) {
        try {
          soSchemes = List<Map<String, dynamic>>.from(await client.from('scheme_redemptions')
              .select('id, scheme_id, scheme_name, benefit_type, meta')
              .eq('voucher_type', 'SO').eq('voucher_id', soIdForSchemes).order('applied_at', ascending: true));
        } catch (_) {}
      }
      setState(() {
        _soSchemes = soSchemes;
        _reviewFlow = reviewFlow;
        _superviseFlow = superviseFlow;
        _canSupervise = canSup;
        _priceEditable = priceEditable;
        _schemesEnabled = schemesOn;
        _appliedSchemes = appliedSchemes;
        _loadLiveProgram();
        _pack = packInfo;
        _detail = Map<String,dynamic>.from(inv);
        _items = List<Map<String,dynamic>>.from(items);
        _meta = meta;
        final siRemarks = (inv['remarks'] as String?)?.trim() ?? '';
        final soRemarks = (inv['sales_orders']?['remarks'] as String?)?.trim() ?? '';
        _remarksCtrl.text = siRemarks.isNotEmpty ? siRemarks : soRemarks;
        _datesEditable = datesEd;
        _detailLoading = false;
      });
    } catch (_) { setState(() => _detailLoading = false); }
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating));
  }

  Future<void> _pickDate() async {
    final cur = _detail['voucher_date'] != null ? DateTime.tryParse(_detail['voucher_date'] as String) : null;
    final picked = await showDatePicker(context: context, initialDate: cur ?? DateTime.now(),
        firstDate: DateTime(2020), lastDate: DateTime(2100));
    if (picked == null) return;
    final iso = DateFormat('yyyy-MM-dd').format(picked);
    try {
      await Supabase.instance.client.from('sales_invoices').update({'voucher_date': iso}).eq('id', _detail['id']);
      if (mounted) setState(() => _detail['voucher_date'] = iso);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  bool get _isLocked => _detail['is_locked'] as bool? ?? true;
  bool get _isAdmin { final r = ref.read(currentUserProvider)?.role; return r == WebUserRole.masterAdmin || r == WebUserRole.admin; }
  bool get _canEditDate => (_datesEditable || _isAdmin) && !_isLocked && !(_detail['is_voided'] as bool? ?? false);
  bool get _canDelete {
    final role = ref.read(currentUserProvider)?.role;
    return role == WebUserRole.masterAdmin || role == WebUserRole.admin;
  }

  String? get _reviewStatus => _detail['review_status'] as String?;
  bool get _isPendingReview => _reviewStatus == 'pending';
  bool get _isRejected => _reviewStatus == 'rejected';

  // Derives the list/badge status from booleans + review_status.
  String _siStatus(Map inv) {
    if (inv['is_voided'] == true) return 'voided';
    if (inv['is_locked'] == true) return 'posted';
    if (_reviewFlow) {
      final rs = inv['review_status'] as String?;
      if (rs == 'pending') return 'under_review';
      if (rs == 'rejected') return 'rejected';
    }
    return 'draft';
  }

  Future<void> _cancelSI() async {
    final confirm = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Cancel / Void Sales Invoice?'),
      content: Text('Void ${_detail['voucher_number']}? Its accounting entries will be reversed, stock movements undone, and the Delivery Order released for re-invoicing. An audit trail is kept; this cannot be undone.'),
      actions: [
        TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Keep')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger),
            onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Void')),
      ],
    ));
    if (confirm != true) return;

    try {
      final vNum = _detail['voucher_number'] as String? ?? '';
      // 1) void the invoice -> DB trigger reverses GL and restores stock
      await Supabase.instance.client.from('sales_invoices').update({
        'is_voided': true,
        'voided_at': DateTime.now().toUtc().toIso8601String(),
        'voided_by': ref.read(currentUserProvider)?.id,
      }).eq('id', _detail['id']);

      // 2) release the DO so it can be invoiced again
      final doId = _detail['do_id'] as String?;
      if (doId != null) {
        await Supabase.instance.client.from('delivery_orders').update({
          'status': 'saved',
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        }).eq('id', doId);
      }

      await _logAudit(_detail['id'] as String, 'cancelled', 'Voucher $vNum voided -- GL & stock reversed, DO released');
      _showSnack('Voided -- accounting reversed, DO available again');
      await _loadList();
      _loadDetail(_detail['id'] as String);
    } catch (e) {
      _showSnack(friendlyError('Could not void', e));
    }
  }

  // ── Supervision: a NON-BLOCKING admin review mark (org.si_supervise_flow).
  // Independent of posting — the invoice posts regardless of supervision.
  Future<void> _supervise() async {
    if (!_canSupervise) { _showSnack('You are not allowed to supervise'); return; }
    if (_superviseBusy) return;
    setState(() => _superviseBusy = true);
    final userId = ref.read(currentUserProvider)?.id;
    final userName = ref.read(currentUserProvider)?.name;
    final now = DateTime.now().toUtc().toIso8601String();
    String? sigUrl; String? stampUrl;
    try { final u = await Supabase.instance.client.from('users').select('signature_url').eq('id', userId ?? '').maybeSingle(); sigUrl = u?['signature_url'] as String?; } catch (_) {}
    try { final s = await Supabase.instance.client.from('app_config').select('value').eq('org_id', _orgId ?? '').eq('key', 'org.stamp_url').maybeSingle(); stampUrl = s?['value'] as String?; } catch (_) {}
    try {
      await Supabase.instance.client.from('sales_invoices').update({
        'supervised_by': userId, 'supervised_at': now,
        'supervised_by_name': userName,
        'supervised_signature_url': sigUrl,
        'supervised_stamp_url': stampUrl,
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'supervised', 'Supervised by ${userName ?? userId ?? 'admin'}');
      if (mounted) {
        setState(() {
        _detail['supervised_by'] = userId; _detail['supervised_at'] = now;
        _detail['supervised_by_name'] = userName;
        _detail['supervised_signature_url'] = sigUrl;
        _detail['supervised_stamp_url'] = stampUrl;
        // Patch the list row too so an active "Pending" supervision filter
        // drops this invoice instantly, without a reload.
        final idx = _invoices.indexWhere((r) => r['id'] == _detail['id']);
        if (idx >= 0) _invoices[idx]['supervised_at'] = now;
      });
      }
      ref.invalidate(siSupervisePendingProvider);
      _showSnack('Marked as supervised');
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
    finally { if (mounted) setState(() => _superviseBusy = false); }
  }

  // ── Bulk supervision: mark pending (unsupervised, non-voided) invoices as
  // supervised in one action. With [onlyIds] it supervises just those (the
  // ticked selection); otherwise every pending invoice in the current view.
  Future<void> _bulkSupervise({Set<String>? onlyIds}) async {
    if (!_canSupervise) { _showSnack('You are not allowed to supervise'); return; }
    if (_superviseBusy) return;
    final ids = _invoices
        .where((i) => i['supervised_at'] == null && i['is_voided'] != true)
        .map((i) => i['id'] as String)
        .where((id) => onlyIds == null || onlyIds.contains(id))
        .toList();
    if (ids.isEmpty) { _showSnack('Nothing pending to supervise'); return; }
    final scope = onlyIds == null ? 'all' : 'selected';
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: Text(onlyIds == null ? 'Supervise all pending?' : 'Supervise selected?'),
      content: Text('Mark $scope ${ids.length} pending sales invoice(s) as supervised? '
          'This is a review mark only — it does not affect posting or the ledger.'),
      actions: [
        TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: Text('Supervise ${ids.length}')),
      ],
    ));
    if (ok != true) return;
    setState(() => _superviseBusy = true);
    final userId = ref.read(currentUserProvider)?.id;
    final userName = ref.read(currentUserProvider)?.name;
    final now = DateTime.now().toUtc().toIso8601String();
    String? sigUrl; String? stampUrl;
    try { final u = await Supabase.instance.client.from('users').select('signature_url').eq('id', userId ?? '').maybeSingle(); sigUrl = u?['signature_url'] as String?; } catch (_) {}
    try { final s = await Supabase.instance.client.from('app_config').select('value').eq('org_id', _orgId ?? '').eq('key', 'org.stamp_url').maybeSingle(); stampUrl = s?['value'] as String?; } catch (_) {}
    try {
      for (var i = 0; i < ids.length; i += 100) {
        final chunk = ids.sublist(i, i + 100 > ids.length ? ids.length : i + 100);
        await Supabase.instance.client.from('sales_invoices').update({
          'supervised_by': userId, 'supervised_at': now,
          'supervised_by_name': userName,
          'supervised_signature_url': sigUrl,
          'supervised_stamp_url': stampUrl,
        }).inFilter('id', chunk);
        try {
          await Supabase.instance.client.from('voucher_audit_log').insert([
            for (final id in chunk)
              {
                'org_id': _orgId, 'voucher_type': 'SI', 'voucher_id': id,
                'action': 'supervised',
                'details': 'Bulk supervised by ${userName ?? userId ?? 'admin'}',
                'performed_by': userId,
              }
          ]);
        } catch (_) { /* audit is best-effort */ }
      }
      if (mounted) {
        setState(() {
        final idset = ids.toSet();
        for (final inv in _invoices) {
          if (idset.contains(inv['id'])) {
            inv['supervised_at'] = now; inv['supervised_by'] = userId; inv['supervised_by_name'] = userName;
          }
        }
        if (_detail.isNotEmpty && idset.contains(_detail['id'])) {
          _detail['supervised_by'] = userId; _detail['supervised_at'] = now;
          _detail['supervised_by_name'] = userName;
          _detail['supervised_signature_url'] = sigUrl;
          _detail['supervised_stamp_url'] = stampUrl;
        }
        _supSelected.clear();
      });
      }
      ref.invalidate(siSupervisePendingProvider);
      _showSnack('Supervised ${ids.length} sales invoice(s)');
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
    finally { if (mounted) setState(() => _superviseBusy = false); }
  }

  Future<void> _clearSupervision() async {
    if (!_canSupervise) return;
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Clear supervision?'),
      content: const Text('Remove the supervised mark on this invoice? This does not affect posting or the ledger.'),
      actions: [TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Clear'))],
    ));
    if (ok != true) return;
    try {
      await Supabase.instance.client.from('sales_invoices').update({
        'supervised_by': null, 'supervised_at': null,
        'supervised_by_name': null, 'supervised_signature_url': null, 'supervised_stamp_url': null,
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'unsupervised', null);
      if (mounted) {
        setState(() {
        _detail['supervised_by'] = null; _detail['supervised_at'] = null;
        _detail['supervised_by_name'] = null; _detail['supervised_signature_url'] = null; _detail['supervised_stamp_url'] = null;
        final idx = _invoices.indexWhere((r) => r['id'] == _detail['id']);
        if (idx >= 0) _invoices[idx]['supervised_at'] = null;
      });
      }
      ref.invalidate(siSupervisePendingProvider);
      _showSnack('Supervision cleared');
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Widget _printChoiceTile(BuildContext ctx, String value, IconData icon, String title, String sub) => InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => Navigator.of(ctx, rootNavigator: true).pop(value),
        child: Container(
          width: 340,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(border: Border.all(color: AppTheme.border), borderRadius: BorderRadius.circular(8)),
          child: Row(children: [
            Icon(icon, color: AppTheme.primary),
            const SizedBox(width: 12),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14)),
              const SizedBox(height: 2),
              Text(sub, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
            ])),
          ]),
        ),
      );

  // Free-of-charge lines, kept out of the priced table (same split as the printed invoice).
  Widget _focGoodsCard() {
    final foc = _items.where((it) => it['is_foc'] == true).toList();
    double totalQty = 0;
    for (final it in foc) { totalQty += (it['qty_delivered'] as num?)?.toDouble() ?? 0; }
    const amberDark = Color(0xFF92400E);
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFFCD34D)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Container(
          color: const Color(0xFFFEF3C7),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(children: [
            const Icon(Icons.card_giftcard_outlined, size: 17, color: amberDark),
            const SizedBox(width: 8),
            const Text('FOC goods (free of charge)', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14, color: amberDark)),
            const Spacer(),
            Text('${foc.length} free line${foc.length == 1 ? '' : 's'}', style: const TextStyle(fontSize: 12, color: amberDark)),
          ]),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(children: [
            Expanded(flex: 5, child: Text('PRODUCT', style: ErpLook.th())),
            Expanded(flex: 1, child: Text('UOM', style: ErpLook.th())),
            Expanded(flex: 2, child: Text('QTY', style: ErpLook.th())),
            Expanded(flex: 3, child: Text('SCHEME', style: ErpLook.th())),
          ]),
        ),
        ...foc.map((item) => Column(children: [
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(children: [
              Expanded(flex: 5, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(item['products']?['name'] as String? ?? '', style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                if (item['products']?['sku'] != null)
                  Text(item['products']['sku'] as String, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
              ])),
              Expanded(flex: 1, child: Text(item['uoms']?['abbreviation'] as String? ?? '-', style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary))),
              Expanded(flex: 2, child: Text(_n4((item['qty_delivered'] as num?)?.toDouble() ?? 0), style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13))),
              Expanded(flex: 3, child: Text((item['scheme_name'] as String?) ?? '', overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
            ]),
          ),
        ])),
        const Divider(height: 1),
        Container(
          color: const Color(0xFFF8FAFC),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(children: [
            const Expanded(flex: 6, child: Text('Total free pieces', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13))),
            Expanded(flex: 2, child: Text(_n4(totalQty), style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13))),
            const Expanded(flex: 3, child: Text('Value 0', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
          ]),
        ),
      ]),
    );
  }

  Future<void> _printSI({bool share = false, bool? standard}) async {
    // Admin toggle org.si_print_choice: ask which version to print. Print-level only, nothing is saved.
    if (standard == null && _isLocked) {
      bool ask = false;
      try {
        final c = await Supabase.instance.client.from('app_config').select('value')
            .eq('org_id', _orgId ?? '').eq('key', 'org.si_print_choice').maybeSingle();
        ask = (c?['value'] as String?) == 'true';
      } catch (_) {}
      if (ask) {
        if (!mounted) return;
        final choice = await showDialog<String>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(share ? 'Share which invoice?' : 'Print which invoice?'),
            content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              _printChoiceTile(ctx, 'standard', Icons.receipt_long_outlined, 'Standard invoice',
                  'Product prices from the price list, no discount applied.'),
              const SizedBox(height: 8),
              _printChoiceTile(ctx, 'internal', Icons.local_offer_outlined, 'Internal invoice',
                  'Shows the discounted prices, as saved.'),
            ]),
            actions: [TextButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(), child: const Text('Cancel'))],
          ),
        );
        if (choice == null) return;
        return _printSI(share: share, standard: choice == 'standard');
      }
    }
    final std = standard ?? false; // standard = list price, no discount (print only)
    final user = ref.read(currentUserProvider);
    // A draft invoice prints its lines and totals too; the page carries a DRAFT watermark until it is saved.
    final lines = _items.where((it) => it['is_foc'] != true).map((it) {
      final qty = (it['qty_delivered'] as num?)?.toDouble() ?? 0;
      final price = (it['unit_price'] as num?)?.toDouble() ?? 0;
      final discPct = std ? 0.0 : (double.tryParse(_discountCtrl[it['id'] as String]?.text ?? '0') ?? 0).clamp(0.0, 100.0);
      final lineTotal = (qty * price) * (1 - discPct / 100);
      return VoucherLine(
        product: it['products']?['name'] as String? ?? '-',
        sku: it['products']?['sku'] as String?,
        uom: it['uoms']?['abbreviation'] as String?,
        qty: qty,
        unitPrice: price,
        discountPct: discPct,
        lineTotal: lineTotal,
        showPackSize: _pack.size,
        showPackQty: _pack.qty,
        packSize: _pack.packSizeOf(it['product_id']),
        packQty: _pack.packQtyOf(it['product_id'], qty),
      );
    }).toList();
    final focLines = _items.where((it) => it['is_foc'] == true).map((it) => VoucherLine(
      product: it['products']?['name'] as String? ?? '-',
      sku: it['products']?['sku'] as String?,
      uom: it['uoms']?['abbreviation'] as String?,
      qty: (it['qty_delivered'] as num?)?.toDouble() ?? 0,
    )).toList();

    double subtotal = 0, discountTotal = 0;
    for (final l in lines) {
      subtotal += l.qty * (l.unitPrice ?? 0);
      discountTotal += l.qty * (l.unitPrice ?? 0) * ((l.discountPct ?? 0) / 100);
    }

    final date = _detail['voucher_date'] != null
        ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : null;
    // Customer details may be direct on the invoice or nested via the SO.
    final cust = (_detail['customers'] as Map?) ?? (_detail['sales_orders']?['customers'] as Map?);
    final createdAt = _detail['created_at'] != null
        ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(_detail['created_at'] as String).toLocal()) : null;
    final soVoucher = _detail['sales_orders']?['voucher_number'] as String?;
    final doVoucher = _detail['delivery_orders']?['voucher_number'] as String?;
    final refs = <String, String>{};
    if (soVoucher != null) refs['SO #'] = soVoucher;
    if (doVoucher != null) refs['DO #'] = doVoucher;

    // Admin toggle org.si_aging_footer: customer aging grid and current balance at the end of the page.
    VoucherAging? agingFooter;
    try {
      final oid = _orgId;
      final cid = (_detail['customer_id'] as String?) ?? (_detail['sales_orders']?['customer_id'] as String?);
      if (oid != null && cid != null) {
        final c = await Supabase.instance.client.from('app_config').select('value')
            .eq('org_id', oid).eq('key', 'org.si_aging_footer').maybeSingle();
        if ((c?['value'] as String?) == 'true') {
          final d = await CustomerAgingData.fetch(oid, cid, withDetail: false);
          if (d.error == null) agingFooter = d.toVoucherAging();
        }
      }
    } catch (_) {}

    await VoucherPdf.printVoucher(
      share: share,
      aging: agingFooter,
      watermark: VoucherPdf.docMark(_detail),
      voucherNumber: _detail['voucher_number'] as String? ?? '-',
      voucherTypeLabel: 'Sales Invoice',
      checkedByLabel: 'Received By',
      orgName: user?.orgName ?? 'Opstation',
      branchName: _detail['branches']?['name'] as String?,
      date: date,
      customerOrSupplier: cust?['shop_name'] as String? ?? 'Walk-in',
      customerCode: cust?['code'] as String?,
      customerAddress: cust?['address'] as String?,
      customerContact: cust?['contact_person'] as String?,
      customerPhone: cust?['phone'] as String?,
      salespersonName: _meta.salespersonName,
      remarks: _detail['remarks'] as String?,
      lines: lines,
      focLines: focLines.isEmpty ? null : focLines,
      subtotal: subtotal,
      discountTotal: discountTotal,
      grandTotal: subtotal - discountTotal,
      preparedBy: _meta.preparedBy,
      createdAt: createdAt,
      footerNote: _meta.siFooter,
      relatedRefs: refs.isNotEmpty ? refs : null,
      approvedBy: _detail['reviewed_by_name'] as String?,
      approvedAt: _detail['reviewed_at'] != null
          ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(_detail['reviewed_at'] as String).toLocal()) : null,
      approvedSignatureUrl: _detail['reviewer_signature_url'] as String?,
      stampUrl: _detail['review_stamp_url'] as String?,
    );
  }

  Future<void> _toggleLock() async {
    if (!_isLocked && _items.isEmpty) { _showSnack('This voucher has no products. Add at least one product first.'); return; }
    final newLocked = !_isLocked;
    try {
      await Supabase.instance.client.from('sales_invoices').update({
        'is_locked': newLocked,
        'locked_by': newLocked ? ref.read(currentUserProvider)?.id : null,
        'locked_at': newLocked ? DateTime.now().toUtc().toIso8601String() : null,
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, newLocked ? 'locked' : 'unlocked', null);
      _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  Future<void> _logAudit(String voucherId, String action, String? details) async {
    final orgId = _orgId; final userId = ref.read(currentUserProvider)?.id;
    if (orgId == null) return;
    try {
      await Supabase.instance.client.from('voucher_audit_log').insert({
        'org_id': orgId, 'voucher_type': 'SI', 'voucher_id': voucherId,
        'action': action, 'details': details, 'performed_by': userId,
      });
    } catch (_) {}
  }

  // Persists each line's discount/line_total and returns (subtotal, discountTotal).
  // Effective unit price: the edited value when SI prices are editable
  // (org.si_price_editable) and the invoice is unlocked and the line isn't FOC;
  // otherwise the stored unit price.
  double _siPrice(Map<String, dynamic> item) {
    if (_priceEditable && !_isLocked && item['is_foc'] != true) {
      return double.tryParse(_priceCtrl[item['id'] as String]?.text ?? '') ??
          (item['unit_price'] as num?)?.toDouble() ?? 0;
    }
    return (item['unit_price'] as num?)?.toDouble() ?? 0;
  }

  // ── Schemes: detect eligible quantity-slab discount schemes for the invoice
  // lines (real prices) and, on confirm, set each line's discount percent.
  Future<void> _checkSchemes() async {
    if (_schemeBusy) return;
    if (_isLocked) { _showSnack('Unlock the invoice to apply a scheme discount'); return; }
    final orgId = _orgId; if (orgId == null) return;
    final custId = (_detail['customer_id'] as String?) ?? (_detail['sales_orders']?['customer_id'] as String?);
    final branchId = _detail['branch_id'] as String?;
    final lines = _items.where((it) => it['is_foc'] != true).map((it) => {
          'product_id': it['product_id'],
          'qty': (it['qty_delivered'] as num?)?.toDouble() ?? 0,
          'unit_price': _siPrice(it),
        }).toList();
    if (lines.isEmpty) { _showSnack('No priced lines to check'); return; }
    setState(() => _schemeBusy = true);
    try {
      final res = await Supabase.instance.client.rpc('scheme_suggest', params: {
        'p_org': orgId, 'p_branch': branchId, 'p_customer': custId, 'p_lines': lines,
      });
      final all = List<Map<String, dynamic>>.from((res as List?) ?? const []);
      const siTypes = ['qty_slab', 'invoice_discount', 'promo_price'];
      final sis = all.where((s) => siTypes.contains(s['type'])).toList();
      Map<String, dynamic>? elig;
      if (custId != null && sis.any((s) => (s['block_aging_days'] != null) || s['block_over_limit'] == true)) {
        try {
          final e = await Supabase.instance.client.rpc('scheme_customer_eligibility', params: {'p_org': orgId, 'p_customer': custId});
          elig = e is Map ? Map<String, dynamic>.from(e) : null;
        } catch (_) {}
      }
      if (!mounted) return;
      setState(() => _schemeBusy = false);
      if (sis.isEmpty) { _showSnack('No invoice schemes currently apply to this invoice'); return; }
      final chosen = await showSchemeSelectionDialog(
        context: context,
        schemes: sis,
        eligibility: elig,
        user: ref.read(currentUserProvider),
        note: 'Discounts and promo prices are applied to the invoice lines. Review and Save after applying.',
        benefitLabel: (s) {
          final t = s['type'] as String?;
          if (t == 'invoice_discount') {
            final total = (s['discount_total'] as num?)?.toDouble() ?? 0;
            final pct = (s['invoice_percent'] as num?)?.toDouble() ?? 0;
            return 'Whole invoice: ${_n4(pct)}% off (approx Rs ${_n4(total)})';
          } else if (t == 'promo_price') {
            final items = List<Map<String, dynamic>>.from(s['promo_items'] as List? ?? const []);
            final d = items.map((pi) {
              final line = _items.firstWhere((it) => it['product_id'] == pi['product_id'], orElse: () => const {});
              final name = (line['products']?['name'] as String?) ?? 'product';
              return '$name @ Rs ${_n4((pi['promo_price'] as num?))}';
            }).join(', ');
            return 'Promo price: $d';
          } else {
            final total = (s['discount_total'] as num?)?.toDouble() ?? 0;
            final items = List<Map<String, dynamic>>.from(s['discount_items'] as List? ?? const []);
            final d = items.map((di) {
              final line = _items.firstWhere((it) => it['product_id'] == di['product_id'], orElse: () => const {});
              final name = (line['products']?['name'] as String?) ?? 'product';
              return '$name: ${_n4((di['discount_percent'] as num?))}%';
            }).join(', ');
            return '$d  ·  approx Rs ${_n4(total)} off';
          }
        },
      );
      if (chosen == null || chosen.isEmpty) return;
      await _applySiSchemes(chosen, custId, branchId);
    } catch (e) {
      if (mounted) setState(() => _schemeBusy = false);
      _showSnack(friendlyError('Could not check schemes', e));
    }
  }

  Future<void> _applySiSchemes(List<Map<String, dynamic>> schemes, String? custId, String? branchId) async {
    final orgId = _orgId; if (orgId == null) return;
    setState(() => _schemeBusy = true);
    final client = Supabase.instance.client;
    final user = ref.read(currentUserProvider);
    final redemptions = <Map<String, dynamic>>[];
    try {
      for (final s in schemes) {
        final type = s['type'] as String?;
        double benefitAmt = 0;
        if (type == 'qty_slab') {
          // Per-line discount % (highest wins if two schemes touch a line).
          final items = List<Map<String, dynamic>>.from(s['discount_items'] as List? ?? const []);
          for (final di in items) {
            final line = _items.firstWhere((it) => it['is_foc'] != true && it['product_id'] == di['product_id'], orElse: () => const {});
            if (line.isEmpty) continue;
            final id = line['id'] as String;
            final pct = (di['discount_percent'] as num?)?.toDouble() ?? 0;
            final cur = double.tryParse(_discountCtrl[id]?.text ?? '0') ?? 0;
            if (pct > cur) { _discountCtrl[id] ??= TextEditingController(); _discountCtrl[id]!.text = _plain4(pct); }
          }
          benefitAmt = (s['discount_total'] as num?)?.toDouble() ?? 0;
        } else if (type == 'invoice_discount') {
          // Spread the whole-invoice % across every priced line's discount.
          final pct = (s['invoice_percent'] as num?)?.toDouble() ?? 0;
          for (final it in _items.where((it) => it['is_foc'] != true)) {
            final id = it['id'] as String;
            final cur = double.tryParse(_discountCtrl[id]?.text ?? '0') ?? 0;
            final next = (cur + pct).clamp(0.0, 100.0);
            _discountCtrl[id] ??= TextEditingController(); _discountCtrl[id]!.text = _plain4(next);
          }
          benefitAmt = (s['discount_total'] as num?)?.toDouble() ?? 0;
        } else if (type == 'promo_price') {
          // Set the unit price of matching lines to the promo price.
          final items = List<Map<String, dynamic>>.from(s['promo_items'] as List? ?? const []);
          for (final pi in items) {
            final line = _items.firstWhere((it) => it['is_foc'] != true && it['product_id'] == pi['product_id'], orElse: () => const {});
            if (line.isEmpty) continue;
            final id = line['id'] as String;
            final promo = (pi['promo_price'] as num?)?.toDouble() ?? 0;
            final oldPrice = _siPrice(line);
            final qty = (line['qty_delivered'] as num?)?.toDouble() ?? 0;
            if (promo < oldPrice) benefitAmt += (oldPrice - promo) * qty;
            line['unit_price'] = promo; // so _siPrice returns it even when prices aren't editable
            _priceCtrl[id] ??= TextEditingController(); _priceCtrl[id]!.text = _plain4(promo);
          }
        }
        redemptions.add({
          // One log row per scheme per invoice (applying again updates it).
          'id': 'rdm_${_detail['id']}_${s['scheme_id']}',
          'org_id': orgId,
          'scheme_id': s['scheme_id'],
          'scheme_name': s['name'],
          'scheme_type': type,
          'voucher_type': 'SI',
          'voucher_id': _detail['id'],
          'voucher_number': _detail['voucher_number'],
          'customer_id': custId,
          'branch_id': branchId,
          'benefit_type': type == 'promo_price' ? 'price' : 'discount',
          'discount_amount': benefitAmt,
          'applied_by': user?.id,
          'applied_by_name': user?.name,
          'meta': {
            'description': s['description'],
            if (type == 'promo_price') 'promo_items': s['promo_items'] else 'discount_items': s['discount_items'],
          },
        });
      }
      // Persist discounts + prices + recompute totals (without locking).
      final (subtotal, discountTotal) = await _writeItemDiscounts();
      await client.from('sales_invoices').update({
        'subtotal': subtotal, 'discount_total': discountTotal, 'grand_total': subtotal - discountTotal,
      }).eq('id', _detail['id']);
      for (final r in redemptions) {
        await client.from('scheme_redemptions').upsert(r, onConflict: 'org_id,voucher_type,voucher_id,scheme_id');
      }
      // Dealer incentive: lines touched by a scheme that says "not for incentive".
      try {
        for (final s in schemes) {
          final scope = await loadSchemeScope('${s['scheme_id']}');
          if (!scope.excl) continue;
          final type = s['type'] as String?;
          final pids = <String>{
            if (type == 'qty_slab') for (final di in (s['discount_items'] as List? ?? const [])) if (di is Map && ((di['discount_percent'] as num?) ?? 0) > 0) '${di['product_id']}',
            if (type == 'promo_price') for (final pi in (s['promo_items'] as List? ?? const [])) if (pi is Map) '${pi['product_id']}',
          };
          final ids = <String>[
            for (final it in _items)
              if (it['is_foc'] != true && (type == 'invoice_discount' || pids.contains('${it['product_id']}'))) it['id'] as String
          ];
          await tagSchemeLines('sales_invoice_items', ids, '${s['scheme_id']}', '${s['name']}');
        }
      } catch (_) {}
      try {
        await _logAudit(_detail['id'] as String, 'scheme_applied',
            'Applied ${redemptions.map((r) => '"${r['scheme_name']}"').join(', ')}');
      } catch (_) {}
      await _loadDetail(_detail['id'] as String);
      if (mounted) showSchemeSuccess(context, redemptions.length == 1 ? 'Scheme applied — review and Save' : '${redemptions.length} schemes applied — review and Save');
    } catch (e) {
      _showSnack(friendlyError('Could not apply the scheme', e));
    } finally {
      if (mounted) setState(() => _schemeBusy = false);
    }
  }

  // Shows which schemes have been applied to this invoice (name + description).
  Widget _appliedSchemesBanner() => SchemesBanner(title: 'Schemes applied', rows: _appliedSchemes);

  Future<(double, double)> _writeItemDiscounts() async {
    double subtotal = 0, discountTotal = 0;
    for (final item in _items) {
      final qty = (item['qty_delivered'] as num?)?.toDouble() ?? 0;
      final price = _siPrice(item);
      final discPct = (double.tryParse(_discountCtrl[item['id'] as String]?.text ?? '0') ?? 0).clamp(0.0, 100.0);
      final discAmt = qty * price * discPct / 100;
      final lineTotal = (qty * price) - discAmt;
      subtotal += qty * price;
      discountTotal += discAmt;
      await Supabase.instance.client.from('sales_invoice_items').update({'unit_price': price, 'discount': discPct, 'line_total': lineTotal}).eq('id', item['id']);
    }
    return (subtotal, discountTotal);
  }

  // Direct save + lock (used when the review flow is OFF). Locking fires the
  // COGS/GL post trigger (si_cogs_autopost).
  /// Warn before posting an invoice dated before the opening balance date.
  Future<bool> _preOpeningOk() async {
    final d = DateTime.tryParse('${_detail['voucher_date'] ?? ''}');
    if (d == null) return true;
    return confirmPreOpeningDate(context, orgId: ref.read(currentUserProvider)?.orgId, date: d, doc: 'sales invoice');
  }

  Future<void> _saveDiscounts() async {
    if (!await _preOpeningOk()) return;
    try {
      final oldDisc = (_detail['discount_total'] as num?)?.toDouble() ?? 0;
      final oldTotal = (_detail['grand_total'] as num?)?.toDouble() ?? 0;
      final (subtotal, discountTotal) = await _writeItemDiscounts();
      await Supabase.instance.client.from('sales_invoices').update({
        'subtotal': subtotal, 'discount_total': discountTotal, 'grand_total': subtotal - discountTotal,
        'is_locked': true,
        'locked_by': ref.read(currentUserProvider)?.id,
        'locked_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'saved',
          'Discount: ${money(oldDisc)} → ${money(discountTotal)} · Total: ${money(oldTotal)} → ${money(subtotal - discountTotal)}');
      _showSnack('Saved & locked');
      await _loadList();
      _loadDetail(_detail['id'] as String);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  // Review flow: save the invoice's numbers but do NOT lock (so nothing posts),
  // and park it as pending for an admin to review.
  Future<void> _sendForReview() async {
    try {
      final (subtotal, discountTotal) = await _writeItemDiscounts();
      await Supabase.instance.client.from('sales_invoices').update({
        'subtotal': subtotal, 'discount_total': discountTotal, 'grand_total': subtotal - discountTotal,
        'review_status': 'pending',
        'remarks': _remarksCtrl.text.trim().isEmpty ? null : _remarksCtrl.text.trim(),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      setState(() => _detail['review_status'] = 'pending');
      await _logAudit(_detail['id'] as String, 'sent_for_review', 'Sales Invoice sent for admin review');
      _showSnack('Sent for review — an admin will approve and post it');
      await _loadList();
      _loadDetail(_detail['id'] as String);
      ref.invalidate(siReviewPendingProvider);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  // Review flow: admin approves a pending invoice, which locks (posts) it and
  // records the reviewer + snapshots their signature and the org stamp.
  Future<void> _approveAndPost() async {
    if (_items.isEmpty) { _showSnack('This voucher has no products. Add at least one product first.'); return; }
    if (!_isAdmin) { _showSnack('Only admins can approve'); return; }
    if (!await _preOpeningOk()) return;
    if (!mounted) return;
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Approve & post invoice?'),
      content: const Text('This posts the invoice (locks it and books COGS to the ledger) and records you as the reviewer. This cannot be undone by non-admins.'),
      actions: [TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.success), onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Approve & Post'))],
    ));
    if (ok != true) return;
    SavingOverlay.show(context, label: 'Posting…');
    try {
      final userId = ref.read(currentUserProvider)?.id;
      final now = DateTime.now().toUtc().toIso8601String();
      final (subtotal, discountTotal) = await _writeItemDiscounts();
      final upd = <String, dynamic>{
        'subtotal': subtotal, 'discount_total': discountTotal, 'grand_total': subtotal - discountTotal,
        'is_locked': true, 'locked_by': userId, 'locked_at': now,
        'review_status': 'approved', 'reviewed_by': userId,
        'reviewed_by_name': ref.read(currentUserProvider)?.name, 'reviewed_at': now,
      };
      final c = Supabase.instance.client;
      try { final u = await c.from('users').select('signature_url').eq('id', userId ?? '').maybeSingle();
        if (u?['signature_url'] != null) upd['reviewer_signature_url'] = u!['signature_url']; } catch (_) {}
      try { final s = await c.from('app_config').select('value').eq('org_id', _orgId ?? '').eq('key', 'org.stamp_url').maybeSingle();
        if (s?['value'] != null) upd['review_stamp_url'] = s!['value']; } catch (_) {}
      await c.from('sales_invoices').update(upd).eq('id', _detail['id']);
      await _logAudit(_detail['id'] as String, 'approved', 'Reviewed & posted');
      _showSnack('Approved & posted');
      await _loadList();
      _loadDetail(_detail['id'] as String);
      ref.invalidate(siReviewPendingProvider);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
    finally { SavingOverlay.hide(); }
  }

  // Review flow: admin rejects a pending invoice back to the creator with a reason.
  Future<void> _reject() async {
    if (!_isAdmin) { _showSnack('Only admins can reject'); return; }
    final reasonCtrl = TextEditingController();
    final ok = await showDialog<bool>(context: context, builder: (_) => AlertDialog(
      title: const Text('Reject invoice?'),
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('The creator will see it as Rejected and can edit and resend it.', style: TextStyle(fontSize: 12.5)),
        const SizedBox(height: 10),
        TextField(controller: reasonCtrl, minLines: 2, maxLines: 4, autofocus: true,
          decoration: const InputDecoration(labelText: 'Reason (optional)', border: OutlineInputBorder())),
      ]),
      actions: [
        TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger), onPressed: () => Navigator.of(context, rootNavigator: true).pop(true), child: const Text('Reject')),
      ],
    ));
    final reason = reasonCtrl.text.trim();
    reasonCtrl.dispose();
    if (ok != true) return;
    try {
      await Supabase.instance.client.from('sales_invoices').update({
        'review_status': 'rejected',
        'review_reason': reason.isEmpty ? null : reason,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', _detail['id']);
      setState(() { _detail['review_status'] = 'rejected'; _detail['review_reason'] = reason.isEmpty ? null : reason; });
      await _logAudit(_detail['id'] as String, 'rejected', reason.isEmpty ? 'Invoice rejected' : 'Rejected: $reason');
      _showSnack('Invoice rejected');
      await _loadList();
      _loadDetail(_detail['id'] as String);
      ref.invalidate(siReviewPendingProvider);
    } catch (e) { _showSnack(friendlyError('That did not save', e)); }
  }

  int _siStatusCount(String st) {
    if (st == 'all') return _invoices.length;
    return _invoices.where((i) => _siStatus(i) == st).length;
  }

  Widget _siListBadge(Map inv) {
    final st = _siStatus(inv);
    late final Color color; late final IconData icon; late final String label;
    switch (st) {
      case 'voided':       color = AppTheme.danger;  icon = Icons.block;             label = 'Voided'; break;
      case 'posted':       color = AppTheme.success;  icon = Icons.check_circle;      label = 'Processed'; break;
      case 'under_review': color = Colors.blue;       icon = Icons.hourglass_top;     label = 'Under Review'; break;
      case 'rejected':     color = AppTheme.danger;   icon = Icons.cancel_outlined;   label = 'Rejected'; break;
      default:             color = Colors.orange;     icon = Icons.pending_outlined;  label = 'Pending';
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(color: color.withOpacity(0.12), borderRadius: BorderRadius.circular(ErpLook.pill(4))),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 10, color: color),
        const SizedBox(width: 3),
        Text(label, style: TextStyle(color: color, fontSize: 9, fontWeight: FontWeight.w700)),
      ]),
    );
  }

  Widget _siFilterChip(String value, String label) {
    final active = _siStatusFilter == value;
    final count = _siStatusCount(value);
    return GestureDetector(
      onTap: () => setState(() => _siStatusFilter = value),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(
          color: active ? AppTheme.primary : Colors.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: active ? AppTheme.primary : AppTheme.border),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: active ? Colors.white : AppTheme.textSecondary)),
          const SizedBox(width: 5),
          Text('$count', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: active ? Colors.white70 : AppTheme.textSecondary)),
        ]),
      ),
    );
  }

  List<Map<String, dynamic>> get _filteredInvoices => _invoices.where((i) {
    // Status filter (derived from is_voided / is_locked / review_status)
    if (_siStatusFilter != 'all' && _siStatus(i) != _siStatusFilter) return false;
    // Supervision filter (only when the supervise flow is on).
    if (_superviseFlow && _siSupFilter != 'all') {
      final sup = i['supervised_at'] != null;
      if (_siSupFilter == 'yes' && !sup) return false;
      if (_siSupFilter == 'no' && (sup || i['is_voided'] == true)) return false;
    }
    // Found through its remarks on the server: keep it.
    if (_remarkHitIds.contains(i['id'])) return true;
    return matchesQuery('${i['voucher_number'] ?? ''} ${i['sales_orders']?['voucher_number'] ?? ''} ${i['customers']?['shop_name'] ?? ''} ${i['remarks'] ?? ''}', _search);
  }).toList();

  int get _siSupPendingCount => _invoices.where((i) => i['supervised_at'] == null && i['is_voided'] != true).length;

  Widget _siSupChip(String value, String label, {int? count}) {
    final active = _siSupFilter == value;
    return GestureDetector(
      onTap: () => setState(() => _siSupFilter = value),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(
          color: active ? AppTheme.primary : Colors.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: active ? AppTheme.primary : AppTheme.border),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: active ? Colors.white : AppTheme.textSecondary)),
          if (count != null && count > 0) ...[
            const SizedBox(width: 5),
            Text('$count', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: active ? Colors.white70 : Colors.orange)),
          ],
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(erpModernLookProvider); // rebuild when the Classic / Modern look is switched
    return ErpLookScope(child: _buildScreen(context));
  }

  Widget _buildScreen(BuildContext context) {
    ref.listen<Map<String, dynamic>?>(selectedBranchProvider, (prev, next) {
      if (prev?['id'] != next?['id']) {
        setState(() { _selectedId = null; _detail = {}; _items = []; _listLoading = true; });
        _loadList();
      }
    });
    return CollapsibleListPane(
        listChild: Column(children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(children: [
                Row(children: [
                  const Text('Sales Invoices', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.print_outlined, size: 20, color: AppTheme.textSecondary),
                    tooltip: 'Bulk print invoices',
                    visualDensity: VisualDensity.compact,
                    onPressed: () {
                      final nums = _invoices.map((e) => (e['voucher_number'] ?? '').toString()).where((e) => e.isNotEmpty).toList()..sort();
                      // start from the open invoice (else the newest): the range is then typed in
                      final seed = (_detail['voucher_number'] as String?) ?? (nums.isEmpty ? null : nums.last);
                      showBulkPrintInvoices(context,
                        orgId: _orgId ?? '', orgName: ref.read(currentUserProvider)?.orgName ?? 'Opstation',
                        branchId: _branchId,
                        defaultFrom: seed, defaultTo: seed);
                    },
                  ),
                  const ErpLookGear(),
                ]),
                const SizedBox(height: 8),
                TextField(
                  decoration: const InputDecoration(hintText: 'Search SI/SO/customer/remarks...', prefixIcon: Icon(Icons.search, size: 16), isDense: true, contentPadding: EdgeInsets.symmetric(vertical: 8)),
                  onChanged: (v) {
                    setState(() => _search = v);
                    _searchDebounce?.cancel();
                    _searchDebounce = Timer(const Duration(milliseconds: 350), () { if (mounted) _loadList(); });
                  },
                ),
                const SizedBox(height: 8),
                // Status filter chips
                Align(
                  alignment: Alignment.centerLeft,
                  child: Wrap(spacing: 6, runSpacing: 6, children: [
                    _siFilterChip('all', 'All'),
                    _siFilterChip('draft', 'Pending'),
                    if (_reviewFlow) ...[
                        _siFilterChip('under_review', 'Under Review'),
                        _siFilterChip('rejected', 'Rejected'),
                    ],
                    _siFilterChip('posted', 'Posted'),
                    _siFilterChip('voided', 'Voided'),
                  ]),
                ),
                if (_superviseFlow && _canSupervise) ...[
                  const SizedBox(height: 8),
                  Row(children: [
                    const Text('Supervision', style: TextStyle(fontSize: 10.5, color: AppTheme.textSecondary, fontWeight: FontWeight.w600)),
                    const SizedBox(width: 8),
                    Expanded(child: Wrap(spacing: 6, runSpacing: 6, children: [
                      _siSupChip('all', 'All'),
                      _siSupChip('yes', 'Supervised'),
                      _siSupChip('no', 'Pending', count: _siSupPendingCount),
                    ])),
                  ]),
                  if (_siSupPendingCount > 0) ...[
                    const SizedBox(height: 8),
                    SizedBox(width: double.infinity, child: OutlinedButton.icon(
                      onPressed: _superviseBusy ? null : () => _bulkSupervise(),
                      icon: _superviseBusy
                          ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.done_all, size: 16),
                      label: Text('Supervise all pending ($_siSupPendingCount)',
                          style: const TextStyle(fontSize: 12)),
                    )),
                  ],
                  if (_supSelected.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    SizedBox(width: double.infinity, child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, foregroundColor: Colors.white),
                      onPressed: _superviseBusy ? null : () => _bulkSupervise(onlyIds: _supSelected.toSet()),
                      icon: const Icon(Icons.playlist_add_check, size: 16),
                      label: Text('Supervise selected (${_supSelected.length})', style: const TextStyle(fontSize: 12)),
                    )),
                  ],
                ],
              ]),
            ),
            const Divider(height: 1),
            Expanded(
              child: _listLoading
                  ? const Center(child: BrandSpinner())
                  : _filteredInvoices.isEmpty
                      ? const Center(child: BranchEmptyHint('No invoices', style: TextStyle(color: AppTheme.textSecondary, fontSize: 13)))
                      : VoucherSortedList(items: _filteredInvoices, voidedLast: true, builder: (vsRows) => ListView.separated(
                          itemCount: vsRows.length,
                          separatorBuilder: (_, __) => ErpLook.listDivider(),
                          itemBuilder: (_, i) {
                            final inv = vsRows[i];
                            final isSelected = inv['id'] == _selectedId;
                            return InkWell(
                              onTap: () => _loadDetail(inv['id'] as String),
                              child: Container(
                                color: ErpLook.modern ? null : (isSelected ? AppTheme.primary.withOpacity(0.06) : null),
                                decoration: ErpLook.rowDecoration(isSelected),
                                margin: ErpLook.rowMargin(),
                                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                  Row(children: [
                                    Text(inv['voucher_number'] as String? ?? '-',
                                        style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13,
                                            color: inv['is_voided'] == true ? AppTheme.textSecondary : (isSelected ? AppTheme.primary : Colors.black87),
                                            decoration: inv['is_voided'] == true ? TextDecoration.lineThrough : null,
                                            decorationColor: AppTheme.danger, decorationThickness: 2)),
                                    const Spacer(),
                                    if (_superviseFlow && _canSupervise && inv['supervised_at'] == null && inv['is_voided'] != true) ...[
                                      InkWell(
                                        onTap: () => setState(() {
                                          final id = inv['id'] as String;
                                          if (_supSelected.contains(id)) { _supSelected.remove(id); } else { _supSelected.add(id); }
                                        }),
                                        child: Tooltip(
                                          message: _supSelected.contains(inv['id']) ? 'Selected for supervision' : 'Tick to supervise',
                                          child: Icon(
                                            _supSelected.contains(inv['id']) ? Icons.check_box : Icons.check_box_outline_blank,
                                            size: 16, color: _supSelected.contains(inv['id']) ? AppTheme.primary : Colors.orange),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                    ],
                                    _siListBadge(inv),
                                  ]),
                                  Text('SO: ${inv['sales_orders']?['voucher_number'] ?? '-'} · DO: ${inv['delivery_orders']?['voucher_number'] ?? '-'}',
                                      style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                                  Text(inv['customers']?['shop_name'] as String? ?? 'Walk-in', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                                  Text('Total: ${_n4(inv['grand_total'] as num?)}',
                                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.primary)),
                                ]),
                              ),
                            );
                          })),
            ),
          ]),
        onBack: () => setState(() { _selectedId = null; _detail = {}; _items = []; }),
        detailActive: _selectedId != null,
        detailChild: _selectedId == null
            ? const Center(child: Text('Select a Sales Invoice', style: TextStyle(color: AppTheme.textSecondary)))
            : _detailLoading
                ? const Center(child: BrandSpinner())
                : _buildDetail(),
    );
  }

  Widget _buildDetail() => ErpLook.page(_buildDetailBody());

  Widget _buildDetailBody() {
    double subtotal = 0, discountTotal = 0;
    for (final item in _items) {
      final qty = (item['qty_delivered'] as num?)?.toDouble() ?? 0;
      final price = _siPrice(item);
      final discPct = (double.tryParse(_discountCtrl[item['id'] as String]?.text ?? '0') ?? 0).clamp(0.0, 100.0);
      subtotal += qty * price;
      discountTotal += qty * price * discPct / 100;
    }
    final grandTotal = subtotal - discountTotal;
    // Phones: actions wrap under the title, info stacks, items become cards.
    final narrow = MediaQuery.of(context).size.width < 700;
    Widget infoRow(List<Widget> cells) => narrow
        ? Wrap(spacing: 16, runSpacing: 10, children: [for (final c in cells) SizedBox(width: 150, child: c)])
        : Row(children: [
            for (var i = 0; i < cells.length; i++) ...[
              if (i > 0) const SizedBox(width: 16),
              Expanded(child: cells[i]),
            ],
          ]);

    String joinNn(List<String?> p) => p.where((s) => s != null && s.trim().isNotEmpty && s != '-').join(' · ');
    final siBarKids = <Widget>[
          if (_isLocked) const _LockedBadge(),
          const Spacer(),
          if (_schemesEnabled && !_isLocked && !(_detail['is_voided'] as bool? ?? false)) ...[
            OutlinedButton.icon(
              onPressed: _schemeBusy ? null : _checkSchemes,
              icon: _schemeBusy
                  ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.local_offer_outlined, size: 16, color: AppTheme.primary),
              label: const Text('Schemes'),
              style: OutlinedButton.styleFrom(foregroundColor: AppTheme.primary, side: const BorderSide(color: AppTheme.primary)),
            ),
            const SizedBox(width: 8),
          ],
          if (!_isLocked && !(_detail['is_voided'] as bool? ?? false)) ...[
            if (!_reviewFlow) ...[
              ElevatedButton(onPressed: _saveDiscounts, child: const Text('Save')),
              const SizedBox(width: 8),
            ],
            if (_reviewFlow && !_isPendingReview) ...[
              ElevatedButton.icon(icon: const Icon(Icons.send_outlined, size: 16), label: const Text('Send for Review'), onPressed: _sendForReview),
              const SizedBox(width: 8),
            ],
            if (_reviewFlow && _isPendingReview && _isAdmin) ...[
              OutlinedButton.icon(icon: const Icon(Icons.cancel_outlined, size: 16), label: const Text('Reject'),
                  style: OutlinedButton.styleFrom(foregroundColor: AppTheme.danger, side: const BorderSide(color: AppTheme.danger)), onPressed: _reject),
              const SizedBox(width: 8),
              ElevatedButton.icon(icon: const Icon(Icons.verified_outlined, size: 16), label: const Text('Approve & Post'),
                  style: ElevatedButton.styleFrom(backgroundColor: AppTheme.success), onPressed: _approveAndPost),
              const SizedBox(width: 8),
            ],
            if (_reviewFlow && _isPendingReview && !_isAdmin) ...[
              Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(color: Colors.orange.withOpacity(0.1), borderRadius: BorderRadius.circular(6), border: Border.all(color: Colors.orange.withOpacity(0.4))),
                child: const Row(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.hourglass_top, size: 12, color: Colors.orange), SizedBox(width: 4), Text('Pending review', style: TextStyle(fontSize: 11, color: Colors.orange, fontWeight: FontWeight.w600))])),
              const SizedBox(width: 8),
            ],
          ],
          if (_canEditDate)
            IconButton(
              icon: const Icon(Icons.edit_calendar_outlined, color: AppTheme.textSecondary),
              tooltip: 'Edit date',
              onPressed: _pickDate,
            ),
          // Hide the manual lock toggle while an unlocked invoice is under the
          // review flow — posting must go through Approve. Unlock stays available.
          if (_isLocked || !_reviewFlow)
            IconButton(
              icon: Icon(_isLocked ? Icons.lock_open : Icons.lock_outline, color: _isLocked ? Colors.orange : AppTheme.textSecondary),
              tooltip: _isLocked ? 'Unlock' : 'Lock',
              onPressed: _toggleLock,
            ),
          if (_superviseFlow && _canSupervise && _isLocked && !(_detail['is_voided'] as bool? ?? false)) ...[
            if (_detail['supervised_at'] == null)
              OutlinedButton.icon(
                icon: _superviseBusy
                    ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.verified_user_outlined, size: 16, color: AppTheme.primary),
                label: const Text('Supervise'),
                style: OutlinedButton.styleFrom(foregroundColor: AppTheme.primary, side: const BorderSide(color: AppTheme.primary)),
                onPressed: _superviseBusy ? null : _supervise)
            else
              TextButton.icon(
                icon: const Icon(Icons.verified, size: 16, color: AppTheme.success),
                label: const Text('Supervised', style: TextStyle(color: AppTheme.success)),
                onPressed: _clearSupervision),
            const SizedBox(width: 8),
          ],
          IconButton(
            icon: const Icon(Icons.hourglass_bottom_rounded, color: AppTheme.textSecondary),
            tooltip: 'Customer aging',
            onPressed: () => showCustomerAgingDialog(context, orgId: _orgId ?? '',
                customerId: (_detail['customer_id'] as String?) ?? (_detail['sales_orders']?['customer_id'] as String?),
                customerName: ((_detail['customers'] ?? _detail['sales_orders']?['customers']) as Map?)?['shop_name'] as String? ?? 'Customer'),
          ),
          IconButton(
            icon: const Icon(Icons.print_outlined, color: AppTheme.textSecondary),
            tooltip: 'Print preview',
            onPressed: _printSI,
          ),
          IconButton(
            icon: Icon(Icons.share_outlined, color: Colors.teal.shade700),
            tooltip: 'Share PDF',
            onPressed: () => _printSI(share: true),
          ),
          if (_canDelete && !(_detail['is_voided'] as bool? ?? false))
            TextButton.icon(
              icon: const Icon(Icons.block, size: 18, color: AppTheme.danger),
              label: const Text('Cancel / Void', style: TextStyle(color: AppTheme.danger)),
              onPressed: _cancelSI,
            ),
          if (_detail['is_voided'] as bool? ?? false)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(color: AppTheme.danger.withOpacity(0.1), borderRadius: BorderRadius.circular(6)),
              child: const Text('Voided', style: TextStyle(color: AppTheme.danger, fontSize: 12, fontWeight: FontWeight.w700)),
            ),
    ];
    final siHeroDate = _detail['voucher_date'] != null ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : null;
    final siHero = ErpLook.modern
        ? ErpLook.hero(
            kind: 'Sales Invoice',
            number: _detail['voucher_number'] as String? ?? '-',
            subtitle: joinNn([
              (_detail['customers']?['shop_name'] ?? _detail['sales_orders']?['customers']?['shop_name']) as String?,
              siHeroDate,
              _detail['branches']?['name'] as String?,
            ]),
            steps: [
              ErpFlowStep('Sales Order', _detail['sales_orders']?['voucher_number'] as String? ?? '', ErpStepState.done,
                  onTap: _detail['so_id'] == null ? null : () => _openDoc(context, ref, '/erp/sales', 'Sales Orders', _detail['so_id'] as String?)),
              ErpFlowStep('Delivery Order', _detail['delivery_orders']?['voucher_number'] as String? ?? '', ErpStepState.done,
                  onTap: _detail['do_id'] == null ? null : () => _openDoc(context, ref, '/erp/delivery-orders', 'Delivery Orders', _detail['do_id'] as String?)),
              ErpFlowStep('Sales Invoice', _detail['voucher_number'] as String? ?? '', ErpStepState.current),
            ],
            bar: siBarKids,
          )
        : const SizedBox.shrink();

    return Column(children: [
      if (ErpLook.modern) siHero,
      if (!ErpLook.modern) Container(
        padding: EdgeInsets.symmetric(horizontal: narrow ? 12 : 24, vertical: 12),
        decoration: ErpLook.appBar(),
        child: narrow
            ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            ErpLook.classicOnly(Text(_detail['voucher_number'] as String? ?? '-', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800))),
            ErpLook.classicOnly(const Text('Sales Invoice', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
          ]),
          const SizedBox(width: 12),
          if (_isLocked) const _LockedBadge(),
                ]),
                const SizedBox(height: 6),
                Wrap(spacing: 2, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
          if (_schemesEnabled && !_isLocked && !(_detail['is_voided'] as bool? ?? false)) ...[
            OutlinedButton.icon(
              onPressed: _schemeBusy ? null : _checkSchemes,
              icon: _schemeBusy
                  ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.local_offer_outlined, size: 16, color: AppTheme.primary),
              label: const Text('Schemes'),
              style: OutlinedButton.styleFrom(foregroundColor: AppTheme.primary, side: const BorderSide(color: AppTheme.primary)),
            ),
            const SizedBox(width: 8),
          ],
          if (!_isLocked && !(_detail['is_voided'] as bool? ?? false)) ...[
            if (!_reviewFlow) ...[
              ElevatedButton(onPressed: _saveDiscounts, child: const Text('Save')),
              const SizedBox(width: 8),
            ],
            if (_reviewFlow && !_isPendingReview) ...[
              ElevatedButton.icon(icon: const Icon(Icons.send_outlined, size: 16), label: const Text('Send for Review'), onPressed: _sendForReview),
              const SizedBox(width: 8),
            ],
            if (_reviewFlow && _isPendingReview && _isAdmin) ...[
              OutlinedButton.icon(icon: const Icon(Icons.cancel_outlined, size: 16), label: const Text('Reject'),
                  style: OutlinedButton.styleFrom(foregroundColor: AppTheme.danger, side: const BorderSide(color: AppTheme.danger)), onPressed: _reject),
              const SizedBox(width: 8),
              ElevatedButton.icon(icon: const Icon(Icons.verified_outlined, size: 16), label: const Text('Approve & Post'),
                  style: ElevatedButton.styleFrom(backgroundColor: AppTheme.success), onPressed: _approveAndPost),
              const SizedBox(width: 8),
            ],
            if (_reviewFlow && _isPendingReview && !_isAdmin) ...[
              Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(color: Colors.orange.withOpacity(0.1), borderRadius: BorderRadius.circular(6), border: Border.all(color: Colors.orange.withOpacity(0.4))),
                child: const Row(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.hourglass_top, size: 12, color: Colors.orange), SizedBox(width: 4), Text('Pending review', style: TextStyle(fontSize: 11, color: Colors.orange, fontWeight: FontWeight.w600))])),
              const SizedBox(width: 8),
            ],
          ],
          if (_canEditDate)
            IconButton(
              icon: const Icon(Icons.edit_calendar_outlined, color: AppTheme.textSecondary),
              tooltip: 'Edit date',
              onPressed: _pickDate,
            ),
          // Hide the manual lock toggle while an unlocked invoice is under the
          // review flow — posting must go through Approve. Unlock stays available.
          if (_isLocked || !_reviewFlow)
            IconButton(
              icon: Icon(_isLocked ? Icons.lock_open : Icons.lock_outline, color: _isLocked ? Colors.orange : AppTheme.textSecondary),
              tooltip: _isLocked ? 'Unlock' : 'Lock',
              onPressed: _toggleLock,
            ),
          if (_superviseFlow && _canSupervise && _isLocked && !(_detail['is_voided'] as bool? ?? false)) ...[
            if (_detail['supervised_at'] == null)
              OutlinedButton.icon(
                icon: _superviseBusy
                    ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.verified_user_outlined, size: 16, color: AppTheme.primary),
                label: const Text('Supervise'),
                style: OutlinedButton.styleFrom(foregroundColor: AppTheme.primary, side: const BorderSide(color: AppTheme.primary)),
                onPressed: _superviseBusy ? null : _supervise)
            else
              TextButton.icon(
                icon: const Icon(Icons.verified, size: 16, color: AppTheme.success),
                label: const Text('Supervised', style: TextStyle(color: AppTheme.success)),
                onPressed: _clearSupervision),
            const SizedBox(width: 8),
          ],
          IconButton(
            icon: const Icon(Icons.hourglass_bottom_rounded, color: AppTheme.textSecondary),
            tooltip: 'Customer aging',
            onPressed: () => showCustomerAgingDialog(context, orgId: _orgId ?? '',
                customerId: (_detail['customer_id'] as String?) ?? (_detail['sales_orders']?['customer_id'] as String?),
                customerName: ((_detail['customers'] ?? _detail['sales_orders']?['customers']) as Map?)?['shop_name'] as String? ?? 'Customer'),
          ),
          IconButton(
            icon: const Icon(Icons.print_outlined, color: AppTheme.textSecondary),
            tooltip: 'Print preview',
            onPressed: _printSI,
          ),
          IconButton(
            icon: Icon(Icons.share_outlined, color: Colors.teal.shade700),
            tooltip: 'Share PDF',
            onPressed: () => _printSI(share: true),
          ),
          if (_canDelete && !(_detail['is_voided'] as bool? ?? false))
            TextButton.icon(
              icon: const Icon(Icons.block, size: 18, color: AppTheme.danger),
              label: const Text('Cancel / Void', style: TextStyle(color: AppTheme.danger)),
              onPressed: _cancelSI,
            ),
          if (_detail['is_voided'] as bool? ?? false)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(color: AppTheme.danger.withOpacity(0.1), borderRadius: BorderRadius.circular(6)),
              child: const Text('Voided', style: TextStyle(color: AppTheme.danger, fontSize: 12, fontWeight: FontWeight.w700)),
            ),
                ]),
              ])
            : Row(children: [
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            ErpLook.classicOnly(Text(_detail['voucher_number'] as String? ?? '-', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800))),
            ErpLook.classicOnly(const Text('Sales Invoice', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))),
          ]),
          const SizedBox(width: 12),
          ...siBarKids,
        ]),
      ),

      Expanded(
        child: SingleChildScrollView(
          padding: EdgeInsets.all(narrow ? 12 : 24),
          child: ErpLook.columns(children: [
            // Header info
            Container(
              padding: const EdgeInsets.all(16),
              decoration: ErpLook.card(),
              child: Column(children: [
                if (!ErpLook.modern) ...[
                infoRow([
                  _InfoRow(label: 'SI No.', value: _detail['voucher_number'] as String? ?? '-'),
                  _InfoRow(label: 'Date', value: _detail['voucher_date'] != null
                      ? DateFormat('d MMM yyyy').format(DateTime.parse(_detail['voucher_date'] as String)) : '-'),
                  _InfoRow(label: 'Branch', value: _detail['branches']?['name'] as String? ?? '-'),
                ]),
                const SizedBox(height: 10),
                ],
                infoRow([
                  _InfoRow(
                    label: 'Customer',
                    value: _detail['customers']?['shop_name'] as String? ?? _detail['sales_orders']?['customers']?['shop_name'] as String? ?? 'Walk-in',
                    sub: () {
                      final code = _detail['customers']?['code'] as String? ?? _detail['sales_orders']?['customers']?['code'] as String?;
                      return (code != null && code.isNotEmpty) ? 'Code: $code' : null;
                    }(),
                  ),
                  _InfoRow(label: 'SO #', value: _detail['sales_orders']?['voucher_number'] as String? ?? '-'),
                  _InfoRow(label: 'DO #', value: _detail['delivery_orders']?['voucher_number'] as String? ?? '-'),
                ]),
                const SizedBox(height: 12),
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('REMARKS', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppTheme.textSecondary, letterSpacing: 0.5)),
                  const SizedBox(height: 4),
                  if (_isLocked)
                    Text((_detail['remarks'] as String?)?.trim().isNotEmpty == true ? _detail['remarks'] as String : '—',
                        style: const TextStyle(fontSize: 13))
                  else
                    RemarksField(
                      key: ValueKey('si-remarks-${_detail['id']}'),
                      orgId: _orgId ?? '',
                      initial: _remarksCtrl.text,
                      hint: 'Remarks (carried from the order; saved as you type)',
                      onChanged: (v) => _remarksCtrl.text = v,
                      onSave: (t) async {
                        await Supabase.instance.client.from('sales_invoices').update({'remarks': t}).eq('id', _detail['id']);
                        _detail['remarks'] = t ?? '';
                      },
                    ),
                ]),
              ]),
            ),

            const SizedBox(height: 16),

            // Items
            Container(
              decoration: ErpLook.card(),
              child: Column(children: [
                if (!narrow) Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  decoration: ErpLook.tableHead(),
                  child: Row(children: [
                    Expanded(flex: 4, child: Text(ErpLook.cap('Product'), style: ErpLook.th())),
                    Expanded(flex: 1, child: Text(ErpLook.cap('UOM'), style: ErpLook.th())),
                    if (_pack.qty) Expanded(flex: 2, child: Text(ErpLook.cap('Pack Qty'), style: ErpLook.th())),
                    if (_pack.size) Expanded(flex: 2, child: Text(ErpLook.cap('Pack Size'), style: ErpLook.th())),
                    Expanded(flex: 2, child: Text(ErpLook.cap(_pack.size || _pack.qty ? 'Unit Qty' : 'Qty'), style: ErpLook.th())),
                    Expanded(flex: 2, child: Text(ErpLook.cap('Unit Price'), style: ErpLook.th())),
                    Expanded(flex: 2, child: Text(ErpLook.cap('Discount %'), style: ErpLook.th())),
                    Expanded(flex: 2, child: Text(ErpLook.cap('Disc. Price/Unit'), style: ErpLook.th())),
                    Expanded(flex: 2, child: Text(ErpLook.cap('Line Total'), style: ErpLook.th())),
                  ]),
                ),
                const Divider(height: 1),
                ..._items.where((it) => it['is_foc'] != true).map((item) {
                  final qty = (item['qty_delivered'] as num?)?.toDouble() ?? 0;
                  final price = _siPrice(item);
                  final discPct = (double.tryParse(_discountCtrl[item['id'] as String]?.text ?? '0') ?? 0).clamp(0.0, 100.0);
                  final discAmt = qty * price * discPct / 100;
                  final lineTotal = (qty * price) - discAmt;
                  final priceCell = item['is_foc'] == true
                      ? const Text('Free', style: TextStyle(color: Colors.teal, fontWeight: FontWeight.w600))
                      : (_priceEditable && !_isLocked)
                          ? SizedBox(height: 32, child: TextField(
                              controller: _priceCtrl[item['id'] as String],
                              decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6), border: OutlineInputBorder()),
                              keyboardType: const TextInputType.numberWithOptions(decimal: true),
                              onChanged: (_) => setState(() {}),
                            ))
                          : Text(_n4(price));
                  final discCell = _isLocked
                      ? Text('${discPct.toStringAsFixed(2)} %', style: const TextStyle(color: AppTheme.textSecondary))
                      : SizedBox(height: 32, child: TextField(
                          controller: _discountCtrl[item['id'] as String],
                          decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6), border: OutlineInputBorder(), suffixText: '%'),
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          onChanged: (v) {
                            final val = double.tryParse(v) ?? 0;
                            if (val > 100) {
                              final ctrl = _discountCtrl[item['id'] as String]!;
                              ctrl.text = '100';
                              ctrl.selection = TextSelection.fromPosition(const TextPosition(offset: 3));
                            } else if (val < 0) {
                              final ctrl = _discountCtrl[item['id'] as String]!;
                              ctrl.text = '0';
                              ctrl.selection = TextSelection.fromPosition(const TextPosition(offset: 1));
                            }
                            setState(() {});
                          },
                        ));
                  final nameCell = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      Flexible(child: Text(item['products']?['name'] as String? ?? '', style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13))),
                      if (item['is_foc'] == true) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                          decoration: BoxDecoration(color: Colors.teal.withOpacity(0.12), borderRadius: BorderRadius.circular(3)),
                          child: const Text('FOC', style: TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: Colors.teal)),
                        ),
                      ],
                    ]),
                    if (item['products']?['sku'] != null) Text(item['products']['sku'] as String, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                    if (_showIncentive && schemeTagChip(item) != null) schemeTagChip(item)!,
                  ]);
                  if (narrow) {
                    return Column(children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          nameCell,
                          const SizedBox(height: 8),
                          Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
                            Text('${_n4(qty)} ${item['uoms']?['abbreviation'] as String? ?? ''}  ×  ',
                                style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                            Expanded(child: Align(alignment: Alignment.centerLeft, child: SizedBox(width: 120, child: priceCell))),
                          ]),
                          const SizedBox(height: 8),
                          Row(children: [
                            const Text('Disc. ', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                            SizedBox(width: 90, child: discCell),
                            const Spacer(),
                            Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                              Text(_n4(lineTotal), style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 14)),
                              if (item['is_foc'] != true && discPct > 0)
                                Text('${_n4(price * (1 - discPct / 100))} / unit', style: const TextStyle(fontSize: 11, color: AppTheme.primary)),
                            ]),
                          ]),
                        ]),
                      ),
                      const Divider(height: 1),
                    ]);
                  }
                  return Column(children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                      child: Row(children: [
                        Expanded(flex: 4, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Row(children: [
                            Flexible(child: Text(item['products']?['name'] as String? ?? '', style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13))),
                            if (item['is_foc'] == true) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                decoration: BoxDecoration(color: Colors.teal.withOpacity(0.12), borderRadius: BorderRadius.circular(3)),
                                child: const Text('FOC', style: TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: Colors.teal)),
                              ),
                            ],
                          ]),
                          if (item['products']?['sku'] != null) Text(item['products']['sku'] as String, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                          if (_showIncentive && schemeTagChip(item) != null) schemeTagChip(item)!,
                        ])),
                        Expanded(flex: 1, child: Text(item['uoms']?['abbreviation'] as String? ?? '-', style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13))),
                        if (_pack.qty) Expanded(flex: 2, child: Text(_pack.qtyText(item['product_id'], qty), style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13))),
                        if (_pack.size) Expanded(flex: 2, child: Text(_pack.sizeText(item['product_id']), style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13))),
                        Expanded(flex: 2, child: Text(_n4(qty), style: const TextStyle(fontWeight: FontWeight.w600))),
                        Expanded(flex: 2, child: item['is_foc'] == true
                            ? const Text('Free', style: TextStyle(color: Colors.teal, fontWeight: FontWeight.w600))
                            : (_priceEditable && !_isLocked)
                                ? SizedBox(height: 32, child: TextField(
                                    controller: _priceCtrl[item['id'] as String],
                                    decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6), border: OutlineInputBorder()),
                                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                    onChanged: (_) => setState(() {}),
                                  ))
                                : Text(_n4(price))),
                        Expanded(flex: 2, child: _isLocked
                            ? Text('${discPct.toStringAsFixed(2)} %', style: const TextStyle(color: AppTheme.textSecondary))
                            : SizedBox(height: 32, child: TextField(
                                controller: _discountCtrl[item['id'] as String],
                                decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6), border: OutlineInputBorder(), suffixText: '%'),
                                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                onChanged: (v) {
                                  final val = double.tryParse(v) ?? 0;
                                  if (val > 100) {
                                    final ctrl = _discountCtrl[item['id'] as String]!;
                                    ctrl.text = '100';
                                    ctrl.selection = TextSelection.fromPosition(const TextPosition(offset: 3));
                                  } else if (val < 0) {
                                    final ctrl = _discountCtrl[item['id'] as String]!;
                                    ctrl.text = '0';
                                    ctrl.selection = TextSelection.fromPosition(const TextPosition(offset: 1));
                                  }
                                  setState(() {});
                                },
                              ))),
                        Expanded(flex: 2, child: item['is_foc'] == true
                            ? const Text('Free', style: TextStyle(color: Colors.teal, fontWeight: FontWeight.w600))
                            : Text(_n4(price * (1 - discPct / 100)), style: const TextStyle(fontWeight: FontWeight.w600, color: AppTheme.primary))),
                        Expanded(flex: 2, child: Text(_n4(lineTotal), style: const TextStyle(fontWeight: FontWeight.w700))),
                      ]),
                    ),
                    const Divider(height: 1),
                  ]);
                }),
                // Totals
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    _TotalsRow(label: 'Subtotal', value: _n4(subtotal)),
                    _TotalsRow(label: 'Discount', value: '- ${_n4(discountTotal)}', color: Colors.orange),
                    const Divider(),
                    _TotalsRow(label: 'Grand Total', value: _n4(grandTotal), bold: true),
                  ]),
                ),
                if (_showIncentive) incentiveSummary(_items),
              ]),
            ),
            if (_items.any((it) => it['is_foc'] == true)) ...[
              const SizedBox(height: 16),
              _focGoodsCard(),
            ],

            if (_soSchemes.isNotEmpty) ...[
              const SizedBox(height: 16),
              SchemesBanner(title: 'Schemes on the Sales Order', rows: _soSchemes),
            ],
            if (_appliedSchemes.isNotEmpty) ...[
              const SizedBox(height: 16),
              _appliedSchemesBanner(),
            ],
            const ErpSideBreak(),
            const SizedBox(height: 16),
            _VoucherInfoStrip(
              salesperson: _meta.salespersonName,
              salespersonDiagnostic: _meta.diagnostic,
              customerAddress: ((_detail['customers'] as Map?) ?? (_detail['sales_orders']?['customers'] as Map?))?['address'] as String?,
              customerContact: ((_detail['customers'] as Map?) ?? (_detail['sales_orders']?['customers'] as Map?))?['contact_person'] as String?,
              customerPhone: ((_detail['customers'] as Map?) ?? (_detail['sales_orders']?['customers'] as Map?))?['phone'] as String?,
              preparedBy: _meta.preparedBy,
              createdAt: _detail['created_at'] != null
                  ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(_detail['created_at'] as String).toLocal())
                  : null,
            ),
            const SizedBox(height: 16),
            if (_superviseFlow && _isLocked && !(_detail['is_voided'] as bool? ?? false)) ...[
              Container(margin: const EdgeInsets.only(bottom: 12), padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: (_detail['supervised_at'] != null ? AppTheme.success : Colors.orange).withOpacity(0.07),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: (_detail['supervised_at'] != null ? AppTheme.success : Colors.orange).withOpacity(0.3))),
                child: Row(children: [
                  Icon(_detail['supervised_at'] != null ? Icons.verified : Icons.hourglass_top, size: 16,
                      color: _detail['supervised_at'] != null ? AppTheme.success : Colors.orange),
                  const SizedBox(width: 8),
                  Expanded(child: Text(
                    _detail['supervised_at'] != null
                        ? 'Supervised by ${_detail['supervised_by_name'] ?? 'admin'} on ${DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(_detail['supervised_at'] as String).toLocal())}.'
                        : (_canSupervise
                            ? 'Awaiting supervision. Review this invoice, then tap "Supervise" above. (Non-blocking — it posts regardless.)'
                            : 'Awaiting admin supervision. This does not block posting.'),
                    style: TextStyle(fontSize: 12, color: _detail['supervised_at'] != null ? AppTheme.success : Colors.orange))),
                ])),
            ],
            if (_reviewFlow || _superviseFlow) ...[
              if (_isPendingReview)
                Container(margin: const EdgeInsets.only(bottom: 12), padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(color: Colors.blue.withOpacity(0.06), borderRadius: BorderRadius.circular(8), border: Border.all(color: Colors.blue.withOpacity(0.3))),
                  child: Row(children: [
                    const Icon(Icons.hourglass_top, size: 16, color: Colors.blue), const SizedBox(width: 8),
                    Expanded(child: Text(_isAdmin
                        ? 'Under review. Check the attached documents below, then Approve & Post — or Reject with a reason.'
                        : 'Sent for review. An admin will check the documents and post it.',
                        style: const TextStyle(fontSize: 12, color: Colors.blue))),
                  ])),
              if (_isRejected)
                Container(margin: const EdgeInsets.only(bottom: 12), padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(color: AppTheme.danger.withOpacity(0.07), borderRadius: BorderRadius.circular(8), border: Border.all(color: AppTheme.danger.withOpacity(0.3))),
                  child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Icon(Icons.cancel_outlined, size: 16, color: AppTheme.danger), const SizedBox(width: 8),
                    Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      const Text('Rejected — edit if needed and Send for Review again.', style: TextStyle(fontSize: 12, color: AppTheme.danger, fontWeight: FontWeight.w600)),
                      if ((_detail['review_reason'] as String?)?.isNotEmpty == true) ...[
                        const SizedBox(height: 2),
                        Text('Reason: ${_detail['review_reason']}', style: const TextStyle(fontSize: 11.5, color: AppTheme.danger)),
                      ],
                    ])),
                  ])),
              VoucherDocsPanel(
                voucherType: 'SI',
                voucherId: _detail['id'] as String,
                voucherNumber: _detail['voucher_number'] as String? ?? '',
                bucket: 'si-documents',
                orgId: _orgId ?? '',
                userId: ref.read(currentUserProvider)?.id,
                // Approval/review flow: unchanged — editable only until posted.
                // Supervision flow (non-blocking): the invoice is already posted,
                // so attaching stays open (like GRNs); removing stops once supervised.
                canWrite: !_isLocked || (_superviseFlow && !_reviewFlow && !(_detail['is_voided'] as bool? ?? false)),
                canRemove: !_isLocked ||
                    (_superviseFlow && !_reviewFlow && !(_detail['is_voided'] as bool? ?? false) && _detail['supervised_at'] == null),
                onAudit: (action, fileName) => _logAudit(_detail['id'] as String,
                    action, fileName),
              ),
              const SizedBox(height: 12),
              VoucherRemarksPanel(
                voucherType: 'SI',
                voucherId: _detail['id'] as String,
                orgId: _orgId ?? '',
                userId: ref.read(currentUserProvider)?.id,
                userName: ref.read(currentUserProvider)?.name,
                // New remarks by someone else show as unread with a "Read" button
                // and drive the Sales Invoices badge until acknowledged here.
                trackReads: true,
                unreadSince: kRemarkPendencyStart,
                onRead: () => ref.invalidate(siRemarkPendingProvider),
              ),
              const SizedBox(height: 16),
            ],
            _AuditTrailList(voucherId: _detail['id'] as String, voucherType: 'SI'),
          ]),
        ),
      ),
    ]);
  }
}

// ─── Shared Widgets ───────────────────────────────────────────────────────────

/// Compact info strip shown on every voucher detail page with salesperson,
/// customer contact details, and the user who prepared the voucher.
class _VoucherInfoStrip extends StatelessWidget {
  final String? salesperson;
  final String? salespersonDiagnostic;
  final String? customerAddress;
  final String? customerContact;
  final String? customerPhone;
  final String? preparedBy;
  final String? createdAt;

  const _VoucherInfoStrip({
    this.salesperson,
    this.salespersonDiagnostic,
    this.customerAddress,
    this.customerContact,
    this.customerPhone,
    this.preparedBy,
    this.createdAt,
  });

  @override
  Widget build(BuildContext context) {
    final tiles = <Widget>[];

    // Always render salesperson — visible failure mode beats invisible bug
    tiles.add(_tile(
      Icons.person_pin_outlined,
      'Salesperson',
      (salesperson != null && salesperson!.isNotEmpty)
          ? salesperson!
          : (salespersonDiagnostic ?? 'Not assigned'),
      muted: salesperson == null || salesperson!.isEmpty,
    ));

    final addrLine = customerAddress;
    if (addrLine != null && addrLine.trim().isNotEmpty) {
      tiles.add(_tile(Icons.location_on_outlined, 'Address', addrLine));
    }
    if (customerContact != null && customerContact!.isNotEmpty) {
      tiles.add(_tile(Icons.account_circle_outlined, 'Contact Person', customerContact!));
    }
    if (customerPhone != null && customerPhone!.isNotEmpty) {
      tiles.add(_tile(Icons.phone_outlined, 'Phone', customerPhone!));
    }
    return Container(
      margin: EdgeInsets.only(top: ErpLook.modern ? 0 : 8),
      padding: EdgeInsets.all(ErpLook.modern ? 18 : 12),
      decoration: ErpLook.modern
          ? ErpLook.card()
          : BoxDecoration(
              color: AppTheme.background,
              border: Border.all(color: AppTheme.border),
              borderRadius: BorderRadius.circular(8),
            ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 24, runSpacing: 8, children: tiles),
        if (preparedBy != null && preparedBy!.isNotEmpty) ...[
          const SizedBox(height: 10),
          if (ErpLook.modern) ...[
            const Divider(height: 1),
            const SizedBox(height: 10),
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: _tile(Icons.draw_outlined, 'Prepared by', preparedBy!)),
              if (createdAt != null) ...[
                const SizedBox(width: 12),
                Expanded(child: _tile(Icons.schedule_outlined, 'Prepared on', createdAt!)),
              ],
            ]),
          ] else
          Row(children: [
            const Icon(Icons.draw_outlined, size: 14, color: AppTheme.textSecondary),
            const SizedBox(width: 6),
            Text(
              'Prepared by: ${preparedBy!}${createdAt != null ? "  ·  $createdAt" : ""}',
              style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary, fontStyle: FontStyle.italic),
            ),
          ]),
        ],
      ]),
    );
  }

  Widget _tile(IconData icon, String label, String value, {bool muted = false}) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 320),
      child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon, size: 16, color: AppTheme.textSecondary),
        const SizedBox(width: 6),
        // Flexible so a long value (e.g. a full customer address) wraps within
        // the tile's 320px cap instead of overflowing into the next column.
        Flexible(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Text(label, style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary, letterSpacing: 0.5)),
            Text(value,
                softWrap: true,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  height: 1.3,
                  fontStyle: muted ? FontStyle.italic : FontStyle.normal,
                  color: muted ? AppTheme.textSecondary : null,
                )),
          ]),
        ),
      ]),
    );
  }
}

class _CustomerSelect extends StatelessWidget {
  final List<Map<String, dynamic>> customers;
  final String? selectedId;
  final ValueChanged<String?> onChanged;
  final Future<void> Function()? ensureLoaded;
  final List<Map<String, dynamic>> Function()? liveCustomers;
  const _CustomerSelect({required this.customers, required this.selectedId, required this.onChanged, this.ensureLoaded, this.liveCustomers});

  String _displayName() {
    if (selectedId == null) return 'Walk-in';
    final c = customers.firstWhere((c) => c['id'] == selectedId, orElse: () => {});
    if (c.isEmpty) return 'Walk-in';
    return '${c['shop_name']} (${c['code']})';
  }

  Future<void> _showPicker(BuildContext context) async {
    // Wait for customers if they're still loading, then read the fresh list.
    if ((liveCustomers?.call() ?? customers).isEmpty && ensureLoaded != null) {
      await ensureLoaded!();
    }
    final list = liveCustomers?.call() ?? customers;
    String search = '';
    final result = await showDialog<String?>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) {
          final filtered = list.where((c) =>
            matchesQuery('${c['shop_name'] ?? ''} ${c['code'] ?? ''}', search)
          ).toList();
          return AlertDialog(
            title: Text('Select Customer  ·  ${list.length} total'),
            contentPadding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
            content: SizedBox(
              width: 480,
              height: 460,
              child: Column(children: [
                TextField(
                  autofocus: true,
                  decoration: const InputDecoration(
                    hintText: 'Search by name or code...',
                    prefixIcon: Icon(Icons.search, size: 18),
                    isDense: true,
                  ),
                  onChanged: (v) => setS(() => search = v),
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: ListView(children: [
                    ListTile(
                      dense: true,
                      leading: const Icon(Icons.person_off_outlined, size: 18, color: AppTheme.textSecondary),
                      title: const Text('Walk-in', style: TextStyle(fontStyle: FontStyle.italic, color: AppTheme.textSecondary)),
                      selected: selectedId == null,
                      onTap: () => Navigator.of(ctx, rootNavigator: true).pop('__WALKIN__'),
                    ),
                    const Divider(height: 1),
                    if (filtered.isEmpty)
                      const Padding(padding: EdgeInsets.all(24), child: Center(child: Text('No customers match', style: TextStyle(color: AppTheme.textSecondary))))
                    else
                      ...filtered.map((c) => ListTile(
                        dense: true,
                        leading: const Icon(Icons.store_outlined, size: 18, color: AppTheme.primary),
                        title: Text(c['shop_name'] as String? ?? '', style: const TextStyle(fontWeight: FontWeight.w600)),
                        subtitle: Text(c['code'] as String? ?? '', style: const TextStyle(fontSize: 11)),
                        selected: c['id'] == selectedId,
                        onTap: () => Navigator.of(ctx, rootNavigator: true).pop(c['id'] as String),
                      )),
                  ]),
                ),
              ]),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(), child: const Text('Cancel')),
            ],
          );
        },
      ),
    );
    if (result != null) onChanged(result == '__WALKIN__' ? null : result);
  }

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: () => _showPicker(context),
      borderRadius: BorderRadius.circular(8),
      child: InputDecorator(
        decoration: const InputDecoration(
          labelText: 'Customer',
          isDense: true,
          suffixIcon: Icon(Icons.search, size: 18, color: AppTheme.textSecondary),
        ),
        child: Text(_displayName(), style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: Color(0xFF0F172A))),
      ),
    );
  }
}

class _AuditTrailList extends StatefulWidget {
  final String voucherId;
  final String voucherType;
  const _AuditTrailList({required this.voucherId, required this.voucherType});
  @override
  State<_AuditTrailList> createState() => _AuditTrailListState();
}

class _AuditTrailListState extends State<_AuditTrailList> {
  String get voucherId => widget.voucherId;
  String get voucherType => widget.voucherType;
  bool _open = false; // modern look: collapsed until asked for
  Future<List<Map<String, dynamic>>>? _fut;
  String? _futFor;

  Future<List<Map<String, dynamic>>> _load() async {
    try {
      final res = await Supabase.instance.client.from('voucher_audit_log')
          .select('*')
          .eq('voucher_id', voucherId)
          .eq('voucher_type', voucherType)
          .order('performed_at', ascending: true);
      // Resolve names
      final events = List<Map<String, dynamic>>.from(res);
      final userIds = events.map((e) => e['performed_by'] as String?).where((id) => id != null).toSet().toList();
      final users = userIds.isEmpty ? <Map<String, dynamic>>[] : List<Map<String, dynamic>>.from(
        await Supabase.instance.client.from('users').select('id, name').inFilter('id', userIds.cast<Object>()),
      );
      final nameById = {for (final u in users) u['id'] as String: u['name'] as String? ?? '-'};
      for (final e in events) {
        e['_userName'] = nameById[e['performed_by'] as String?] ?? '-';
      }
      return events;
    } catch (_) { return []; }
  }

  Color _actionColor(String action) {
    switch (action) {
      case 'created': return AppTheme.primary;
      case 'saved': return AppTheme.primary;
      case 'confirmed': return Colors.blue;
      case 'invoiced': return AppTheme.success;
      case 'locked': return Colors.orange;
      case 'unlocked': return AppTheme.textSecondary;
      case 'cancelled': return AppTheme.danger;
      default: return AppTheme.textSecondary;
    }
  }

  IconData _actionIcon(String action) {
    switch (action) {
      case 'created': return Icons.add_circle_outline;
      case 'saved': return Icons.save_outlined;
      case 'confirmed': return Icons.check_circle_outline;
      case 'invoiced': return Icons.receipt_long_outlined;
      case 'locked': return Icons.lock_outline;
      case 'unlocked': return Icons.lock_open_outlined;
      case 'cancelled': return Icons.cancel_outlined;
      default: return Icons.circle_outlined;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_futFor != '$voucherType/$voucherId') { _futFor = '$voucherType/$voucherId'; _fut = _load(); }
    return FutureBuilder<List<Map<String, dynamic>>>(
      future: _fut,
      builder: (_, snap) {
        final events = snap.data ?? [];
        if (snap.connectionState == ConnectionState.waiting) {
          return const SizedBox(height: 60, child: Center(child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))));
        }
        if (events.isEmpty) return const SizedBox.shrink();
        return Container(
          padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
          decoration: ErpLook.card(),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            InkWell(
              onTap: ErpLook.modern ? () => setState(() => _open = !_open) : null,
              child: Row(children: [
                const Icon(Icons.history, size: 14, color: AppTheme.textSecondary),
                const SizedBox(width: 6),
                Text(ErpLook.modern ? 'Audit trail (${events.length})' : 'Audit Trail',
                    style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12, color: AppTheme.textSecondary)),
                if (ErpLook.modern) ...[const Spacer(), Icon(_open ? Icons.expand_less : Icons.expand_more, size: 20, color: AppTheme.textSecondary)],
              ]),
            ),
            if (!ErpLook.modern || _open) const SizedBox(height: 8),
            if (!ErpLook.modern || _open) ...events.map((e) {
              final action = e['action'] as String? ?? '-';
              final user = e['_userName'] as String? ?? '-';
              final at = e['performed_at'] as String?;
              final dt = at != null ? DateFormat(orgTime('d MMM yyyy HH:mm')).format(DateTime.parse(at).toLocal()) : '-';
              final details = e['details'] as String?;
              final color = _actionColor(action);
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Icon(_actionIcon(action), size: 14, color: color),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Row(children: [
                        Text(auditActionLabel(action),
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: color)),
                        const SizedBox(width: 6),
                        Flexible(child: Text('by $user',
                            style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary), overflow: TextOverflow.ellipsis)),
                      ]),
                      if (details != null && details.isNotEmpty)
                        Text(details, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                    ]),
                  ),
                  const SizedBox(width: 12),
                  Text(dt, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
                ]),
              );
            }),
          ]),
        );
      },
    );
  }
}

class _StatusChip extends StatelessWidget {
  final String status;
  final Color color;
  const _StatusChip({required this.status, required this.color});
  @override
  Widget build(BuildContext context) {
    if (ErpLook.modern) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(color: color.withOpacity(0.12), borderRadius: BorderRadius.circular(99)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Container(width: 7, height: 7, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
          const SizedBox(width: 6),
          Text(status, style: TextStyle(color: color, fontSize: 12, fontWeight: FontWeight.w700)),
        ]),
      );
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(color: color.withOpacity(0.1), borderRadius: BorderRadius.circular(6)),
      child: Text(status, style: TextStyle(color: color, fontSize: 12, fontWeight: FontWeight.w600)),
    );
  }
}

class _LockedBadge extends StatelessWidget {
  const _LockedBadge();
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    decoration: BoxDecoration(color: Colors.orange.withOpacity(0.1), borderRadius: BorderRadius.circular(ErpLook.pill(6))),
    child: const Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(Icons.lock_outline, size: 12, color: Colors.orange),
      SizedBox(width: 4),
      Text('Locked', style: TextStyle(color: Colors.orange, fontSize: 11, fontWeight: FontWeight.w600)),
    ]),
  );
}

class _InfoRow extends StatelessWidget {
  final String label;
  final String value;
  final String? sub; // optional secondary line (e.g. customer code)
  const _InfoRow({required this.label, required this.value, this.sub});
  @override
  Widget build(BuildContext context) {
    if (ErpLook.modern) {
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(label.toUpperCase(), style: const TextStyle(fontSize: 10.5, color: Color(0xFF8B95AD), fontWeight: FontWeight.w700, letterSpacing: 0.6)),
        const SizedBox(height: 4),
        Text(value, style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700)),
        if (sub != null && sub!.isNotEmpty) ...[
          const SizedBox(height: 2),
          Text(sub!, style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
        ],
      ]);
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(label, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary, fontWeight: FontWeight.w500)),
      const SizedBox(height: 2),
      Text(value, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
      if (sub != null && sub!.isNotEmpty) ...[
        const SizedBox(height: 1),
        Text(sub!, style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
      ],
    ]);
  }
}

class _TotalsRow extends StatelessWidget {
  final String label;
  final String value;
  final bool bold;
  final Color? color;
  const _TotalsRow({required this.label, required this.value, this.bold = false, this.color});
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 2),
    child: Row(mainAxisSize: MainAxisSize.min, children: [
      Text('$label: ', style: TextStyle(fontSize: bold ? 14 : 12, color: AppTheme.textSecondary, fontWeight: bold ? FontWeight.w700 : FontWeight.w400)),
      Text(value, style: TextStyle(fontSize: bold ? 15 : 13, fontWeight: bold ? FontWeight.w800 : FontWeight.w600, color: color)),
    ]),
  );
}

/// A single credit/aging warning line shown in the DO creation alert.
