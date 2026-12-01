import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/layout/main_layout.dart' show selectedBranchProvider;
import '../../../core/permissions/access_control.dart';
import '../../auth/auth_controller.dart';
import '../presentation/collection_approval.dart';
import '../presentation/record_collection_dialog.dart';

/// "Record collection" for one customer (the Receivables tab of Customer 360).
/// The same dialog as Receipt Vouchers, with the customer fixed. The
/// "Post a CRV with this payment only" switch shows only for a user who has
/// access to Receipt Vouchers; everyone else's payment waits in Pending collections.
Future<RecordedCollection?> openRecordCollection(
  BuildContext context,
  WidgetRef ref, {
  required Map<String, dynamic> customer,
  double outstanding = 0,
}) async {
  final u = ref.read(currentUserProvider);
  final orgId = u?.orgId;
  if (u == null || orgId == null) return null;
  final bid = ref.read(selectedBranchProvider)?['id'] as String?;
  final c = Supabase.instance.client;

  var paperless = false;
  try {
    final r = await c.from('app_config').select('value').eq('org_id', orgId).eq('key', 'org.go_paperless');
    paperless = (r as List).any((e) => '${e['value']}'.toLowerCase() == 'true');
  } catch (_) {}

  final appr = await CollectionApprovalState.load(orgId);
  var canPost = false;
  try {
    final ac = await ref.read(accessProvider.future);
    canPost = ac.canAddDocAt('crv', bid);
  } catch (_) {}

  var cash = <Map<String, dynamic>>[];
  if (canPost) {
    try {
      final res = await c.rpc('get_voucher_master', params: {'p_org_id': orgId});
      final coa = List<Map<String, dynamic>>.from(((res as Map)['coa'] as List?) ?? []);
      bool isLeaf(Map a) => !coa.any((b) => '${b['parent_id']}' == '${a['id']}');
      cash = [
        for (final a in coa)
          if (a['account_group'] == 'Current Assets' && isLeaf(a))
            {'id': a['id'], 'label': '${a['code'] != null ? '${a['code']} — ' : ''}${a['name']}'}
      ];
    } catch (_) {
      canPost = false;
    }
  }

  if (!context.mounted) return null;
  final label = '${customer['code'] != null ? '${customer['code']} — ' : ''}${customer['shop_name'] ?? ''}';
  final preset = {'id': customer['id'], 'label': label, 'phone': customer['phone']};
  final res = await RecordCollectionDialog.show(
    context,
    RecordCollectionDialog(
      orgId: orgId, branchId: bid, userId: u.id, userName: u.name,
      paperless: paperless, customers: [preset], cashAccounts: cash,
      canPost: canPost, presetCustomer: preset, outstanding: outstanding,
      approvalOn: appr.on, canSelfApprove: appr.canSelfApprove,
    ),
  );
  if (res == null || !context.mounted) return res;
  if (res.warning == null && res.sentForApproval) {
    await showSentForApproval(context, res);
    return res;
  }
  final msg = res.warning ??
      (res.voucherNumber != null
          ? 'Saved and posted ${res.voucherNumber}'
          : 'Saved${res.receiptNo.isNotEmpty ? ' · ${res.receiptNo}' : ''} — waiting in Pending collections');
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating));
  return res;
}
