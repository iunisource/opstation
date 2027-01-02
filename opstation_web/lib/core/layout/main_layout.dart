// ignore_for_file: avoid_web_libraries_in_flutter
import '../attendance/web_attendance_button.dart';
import '../../features/fleet/fleet_common.dart' show fleetDueCountProvider, fleetAttentionCountProvider;
import '../../features/erp/widgets/voucher_remarks_panel.dart' show kRemarkPendencyStart;
import '../../features/erp/services/inventory_integrity_data.dart';
import 'dart:async';
import 'dart:html' as html;
import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey, HardwareKeyboard, KeyEvent, KeyUpEvent;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../features/auth/auth_controller.dart';
import '../../features/auth/presentation/change_password_dialog.dart';
import '../../features/auth/presentation/my_pin_dialog.dart';
import '../../features/hr/presentation/hr_attendance_review_screen.dart' show attendanceReviewPendingCountProvider;
import '../theme/app_theme.dart';
import '../permissions/access_control.dart';
import '../permissions/permission_registry.dart';
import '../notifications/notifications_menu_tile.dart';
import '../notifications/notification_bell.dart';
import '../notifications/global_job_alert.dart';
import '../notifications/global_transfer_alert.dart';
import '../notifications/global_po_reject_alert.dart';
import '../notifications/global_sos_alert.dart';
import '../notifications/user_reminders.dart';
import '../notifications/global_badge_sync.dart';
import '../notifications/floating_alerts_host.dart';
import '../onboarding/first_login_tour.dart';
import '../widgets/org_switch_overlay.dart';
import '../station_master/station_master.dart';
import '../../features/support/presentation/request_callback_button.dart';
import '../../features/support/presentation/support_buttons.dart';
import '../../features/billing/presentation/trial_banner.dart';
import 'erp_global_search.dart';
import 'screen_settings_gear.dart';
import 'package:opstation_web/core/offline_cache.dart';
import 'package:opstation_web/core/widgets/brand_logo.dart';
import 'package:opstation_web/core/format/time_format.dart';

// ─── Providers ────────────────────────────────────────────────────────────────

/// Live SOS kill-switch state for the current org, over Supabase realtime (one
/// silent socket per client until the flag flips — no polling). Emits the
/// org_sos row {enabled, active, ...} or null.
final orgSosProvider = StreamProvider<Map<String, dynamic>?>((ref) {
  final orgId = ref.watch(currentUserProvider)?.orgId;
  if (orgId == null) return Stream.value(null);
  return Supabase.instance.client
      .from('org_sos')
      .stream(primaryKey: ['org_id'])
      .eq('org_id', orgId)
      .map((rows) => rows.isEmpty ? null : rows.first);
});

/// Menu badge counts are nice-to-have, so they wait until the landing screen
/// has had the network to itself. Each gate completes once per app session,
/// so later refreshes of a badge (after an approve, etc.) run immediately.
final badgeGateProvider = FutureProvider<void>(
    (ref) => Future<void>.delayed(const Duration(milliseconds: 2500)));
/// The Inventory Integrity badge runs a full integrity check — start it last.
final heavyBadgeGateProvider = FutureProvider<void>(
    (ref) => Future<void>.delayed(const Duration(seconds: 8)));

/// Leave requests waiting for a decision (HR → Leave badge + HR menu badge).
final leavePendingCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  try {
    final res = await Supabase.instance.client
        .from('hr_leave_requests')
        .select('id')
        .eq('org_id', user.orgId!)
        .eq('status', 'pending');
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

/// Employees waiting for approval (HR → Employee Directory badge + HR menu badge).
final employeePendingCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  try {
    final res = await Supabase.instance.client
        .from('hr_employees')
        .select('id')
        .eq('org_id', user.orgId!)
        .eq('approval_status', 'pending')
        .eq('is_voided', false);
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

final orgModulesProvider = FutureProvider<Set<String>>((ref) async {
  // Await full auth resolution so the restored session's JWT is attached before
  // querying; otherwise a cold-start refresh races and returns empty modules,
  // blanking the whole menu.
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return {};
  final client = Supabase.instance.client;
  Future<Set<String>> fetch() async {
    final res = await client
        .from('org_modules')
        .select('module')
        .eq('org_id', user.orgId!)
        .eq('is_enabled', true);
    return {for (final row in res as List) row['module'] as String};
  }
  try {
    var mods = await fetch();
    // Empty = likely the session race (every active org has modules) — retry once.
    if (mods.isEmpty) {
      await Future.delayed(const Duration(milliseconds: 400));
      mods = await fetch();
    }
    return mods;
  } catch (_) {
    return {};
  }
});

// Currently selected branch (global ERP context)
final selectedBranchProvider = StateProvider<Map<String, dynamic>?>((ref) => null);

// Branches available to this user
// Supabase auth events (sign-in, token refresh, session restored on reload).
// Branch loading re-runs on these, so a query that raced the session restore
// (and came back empty under RLS) is repeated once the session is ready.
final _authEventsProvider = StreamProvider<AuthChangeEvent>((ref) =>
    Supabase.instance.client.auth.onAuthStateChange.map((d) => d.event));

final userBranchesProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  final user = ref.watch(currentUserProvider);
  ref.watch(_authEventsProvider);
  if (user == null || user.orgId == null) return [];
  final client = Supabase.instance.client;

  Future<List<Map<String, dynamic>>> fetch() async {
    if (user.role == WebUserRole.erpUser) {
      final res = await client
          .from('erp_user_branches')
          .select('branches(*)')
          .eq('user_id', user.id);
      return (res as List)
          .where((r) =>
              r['branches'] != null &&
              // Processor / off-site (virtual) locations are not operational
              // branches — never offer them as a place to sell/dispatch from.
              !((r['branches'] as Map)['is_virtual'] as bool? ?? false))
          .map((r) => Map<String, dynamic>.from(r['branches'] as Map))
          .toList();
    }
    return List<Map<String, dynamic>>.from(await client
        .from('branches')
        .select()
        .eq('org_id', user.orgId!)
        .eq('is_active', true)
        .eq('is_virtual', false)
        .order('name'));
  }

  // After reopening the browser / signing in, the first request can run before
  // the auth session is attached: RLS then returns ZERO rows (not an error),
  // and the branch selector disappeared until something happened to reload
  // it. Retry a few times, then keep checking in the background.
  for (var attempt = 0; attempt < 4; attempt++) {
    try {
      final rows = await fetch();
      if (rows.isNotEmpty) return rows;
    } catch (_) {}
    await Future.delayed(Duration(milliseconds: 700 * (attempt + 1)));
  }
  final t = Timer(const Duration(seconds: 20), ref.invalidateSelf);
  ref.onDispose(t.cancel);
  return [];
});

// Count of overdue open CRM follow-ups for the current org (sidebar badge).
final crmOverdueCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  try {
    final now = DateTime.now();
    final today =
        '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
    // Unattended = open OR in_progress (an in-progress complaint is still
    // pending). Matches the Follow-ups screen's Overdue tile, which counts both;
    // counting only 'open' left in-progress complaints off the nav badge.
    final res = await client
        .from('customer_activities')
        .select('id')
        .eq('org_id', user.orgId!)
        .inFilter('status', ['open', 'in_progress'])
        .not('due_date', 'is', null)
        .lt('due_date', today);
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

// Count of pending SUPPLIER items — open/in-progress supplier tasks plus open
// supplier complaints — for the current org. Badges CRM → Suppliers and rolls
// into the CRM nav, mirroring the customer follow-ups badge.
final supplierPendingCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  int n = 0;
  try {
    final t = await client
        .from('customer_activities')
        .select('id')
        .eq('org_id', user.orgId!)
        .not('supplier_id', 'is', null)
        .inFilter('status', ['open', 'in_progress']);
    n += (t as List).length;
  } catch (_) {}
  try {
    final c = await client
        .from('crm_complaints')
        .select('id')
        .eq('org_id', user.orgId!)
        .not('supplier_id', 'is', null)
        .inFilter('status', ['open', 'in_progress']);
    n += (c as List).length;
  } catch (_) {}
  return n;
});

// Whether the customer sales-targets feature is enabled for this org. Gates the
// Intelligence → Performance menu item (and target widgets elsewhere). Mirrors
// the org.customer_targets_enabled flag read by the targets screens.
// Admin Settings -> New Product Launch (org.npl_enabled). Gates the Sales menu item.
final nplEnabledProvider = FutureProvider<bool>((ref) async {
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return false;
  try {
    final res = await Supabase.instance.client
        .from('app_config')
        .select('value')
        .eq('org_id', user.orgId!)
        .eq('key', 'org.npl_enabled')
        .maybeSingle();
    return (res?['value'] as String?) == 'true';
  } catch (_) {
    return false;
  }
});

final customerTargetsEnabledProvider = FutureProvider<bool>((ref) async {
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return false;
  final client = Supabase.instance.client;
  try {
    final res = await client
        .from('app_config')
        .select('value')
        .eq('org_id', user.orgId!)
        .eq('key', 'org.customer_targets_enabled')
        .maybeSingle();
    return (res?['value'] as String?) == 'true';
  } catch (_) {
    return false;
  }
});

// Admin Settings → Batch & warranty tracking (org.batch_tracking). Gates the
// Inventory → Batch Tracking menu item.
final batchTrackingEnabledProvider = FutureProvider<bool>((ref) async {
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return false;
  try {
    final res = await Supabase.instance.client.from('app_config').select('value')
        .eq('org_id', user.orgId!).eq('key', 'org.batch_tracking').maybeSingle();
    return (res?['value'] as String?) == 'true';
  } catch (_) {
    return false;
  }
});

// Count of assets with maintenance overdue for the current org (nav badge).
final assetsDueCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  try {
    final cutoff = DateTime.now().add(const Duration(days: 14));
    final c =
        '${cutoff.year.toString().padLeft(4, '0')}-${cutoff.month.toString().padLeft(2, '0')}-${cutoff.day.toString().padLeft(2, '0')}';
    final res = await client
        .from('assets')
        .select('id')
        .eq('org_id', user.orgId!)
        .eq('is_active', true)
        .not('next_maintenance_due', 'is', null)
        .lte('next_maintenance_due', c);
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

// Asset suggestions waiting (SQL 366): a watched account got a new addition and
// nobody has created the asset or dismissed it yet. 0 when not set up / off.
final assetSuggestionCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  try {
    final res = await Supabase.instance.client
        .from('asset_suggestions')
        .select('id')
        .eq('org_id', user.orgId!)
        .eq('status', 'pending');
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

// Asset supervision counter (org.asset_supervise_flow): supervisors see assets
// waiting for a check; whoever last changed an asset sees it if it was rejected.
final assetSupervisePendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  try {
    final cfgRows = await client.from('app_config').select('key,value')
        .eq('org_id', user.orgId!)
        .inFilter('key', ['org.asset_supervise_flow', 'org.asset_supervisor_users']);
    final cfgM = {for (final r in cfgRows as List) r['key'] as String: (r['value']?.toString() ?? '')};
    if (cfgM['org.asset_supervise_flow'] != 'true') return 0;
    final supervisorIds = (cfgM['org.asset_supervisor_users'] ?? '')
        .split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
    var total = 0;
    if (supervisorIds.contains(user.id)) {
      final res = await client.from('assets').select('id')
          .eq('org_id', user.orgId!).eq('is_active', true)
          .filter('supervised_at', 'is', null)
          .filter('rejected_at', 'is', null);
      total += (res as List).length;
    }
    final mine = await client.from('assets').select('id')
        .eq('org_id', user.orgId!).eq('is_active', true).eq('sup_changed_by', user.id)
        .filter('supervised_at', 'is', null)
        .not('rejected_at', 'is', null);
    total += (mine as List).length;
    return total;
  } catch (_) { return 0; }
});

// Reimbursement claims waiting on me: pending (approvers) + approved (payers). SQL 466.
final reimbTodoCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  try {
    final r = await Supabase.instance.client.rpc('reimb_todo_count', params: {'p_org': user.orgId});
    return (r as num?)?.toInt() ?? 0;
  } catch (_) { return 0; }
});

// Licences & Compliance items due soon or expired (SQL 465, nav badge).
final complianceDueCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  try {
    final r = await Supabase.instance.client.rpc('compliance_due_count', params: {'p_org': user.orgId});
    return (r as num?)?.toInt() ?? 0;
  } catch (_) { return 0; }
});

// Count of facility tasks open & overdue for the current org (nav badge).
final facilityDueCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  try {
    final now = DateTime.now();
    final today =
        '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
    final res = await client
        .from('facility_tasks')
        .select('id')
        .eq('org_id', user.orgId!)
        .eq('status', 'open')
        .lt('due_date', today);
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

// Count of purchase orders awaiting approval for the current org (nav badge).
final poPendingApprovalCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final branchId = ref.watch(selectedBranchProvider)?['id'] as String?;
  final client = Supabase.instance.client;
  try {
    final cfg = await client
        .from('app_config')
        .select('value')
        .eq('org_id', user.orgId!)
        .eq('key', 'org.po_approval_required')
        .maybeSingle();
    if ((cfg?['value'] as String?) != 'true') return 0;
    var q = client
        .from('purchase_orders')
        .select('id')
        .eq('org_id', user.orgId!)
        .filter('approved_at', 'is', null)
        .filter('voided_at', 'is', null)
        .neq('status', 'received')
        .eq('is_locked', true);
    if (branchId != null) q = q.eq('branch_id', branchId); // same branch as the PO list
    final res = await q;
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

/// Who gets PO-rejection alerts, from Admin Settings:
///   null   -> no alerts for this user (toggle off, approval flow off, or the
///             user isn't one of the designated recipients)
///   'all'  -> this user is a designated recipient: every rejected PO in the org
///   'mine' -> no users designated: fall back to the PO's creator (own POs only)
Future<String?> poRejectAlertScope(String orgId, String uid) async {
  try {
    final rows = await Supabase.instance.client
        .from('app_config')
        .select('key, value')
        .eq('org_id', orgId)
        .inFilter('key', ['org.po_reject_notify', 'org.po_reject_notify_users', 'org.po_approval_required']);
    final cfg = <String, String>{
      for (final r in rows as List) r['key'] as String: ((r['value'] as String?) ?? '').trim()
    };
    if (cfg['org.po_reject_notify'] != 'true') return null;
    if (cfg['org.po_approval_required'] != 'true') return null;
    final users = (cfg['org.po_reject_notify_users'] ?? '')
        .split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toSet();
    if (users.isEmpty) return 'mine';
    return users.contains(uid) ? 'all' : null;
  } catch (_) {
    return null;
  }
}

/// Rejected, not-yet-acknowledged POs this user should be alerted about.
Future<List<Map<String, dynamic>>> poRejectAlertRows(String orgId, String uid,
    {String select = 'id', String? branchId}) async {
  final scope = await poRejectAlertScope(orgId, uid);
  if (scope == null) return const [];
  var q = Supabase.instance.client
      .from('purchase_orders')
      .select(select)
      .eq('org_id', orgId)
      .not('rejected_at', 'is', null)
      .filter('reject_ack_at', 'is', null)
      .filter('voided_at', 'is', null);
  if (scope == 'mine') q = q.eq('created_by', uid);
  if (branchId != null) q = q.eq('branch_id', branchId);
  final res = await q.order('rejected_at', ascending: false);
  return List<Map<String, dynamic>>.from(res as List);
}

// Count of rejected POs awaiting acknowledgement by this user (nav badge).
// Gated by the Admin Settings toggle + designated users. Clears on acknowledge.
final poRejectedUnackedCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final branchId = ref.watch(selectedBranchProvider)?['id'] as String?;
  try {
    return (await poRejectAlertRows(user.orgId!, user.id, branchId: branchId)).length;
  } catch (_) {
    return 0;
  }
});

// PO close requests waiting for an admin (SQL 365). Admins only — they are the
// only ones who can approve / decline. 0 when the feature isn't set up.
final poCloseRequestCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final r = user.role;
  if (r != WebUserRole.admin && r != WebUserRole.masterAdmin && r != WebUserRole.superAdmin) return 0;
  final branchId = ref.watch(selectedBranchProvider)?['id'] as String?;
  try {
    var q = Supabase.instance.client
        .from('purchase_orders')
        .select('id')
        .eq('org_id', user.orgId!)
        .eq('close_req_status', 'pending')
        .filter('voided_at', 'is', null);
    if (branchId != null) q = q.eq('branch_id', branchId);
    final res = await q;
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

// Count of Payment Advices awaiting approval for the current org (nav badge).
// Duplicate references still to supervise — only when org.dupref_supervise_flow
// is ON and this user may supervise (admins + org.dupref_supervisor_users).
final dupRefPendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  try {
    final cfg = await client.from('app_config').select('key, value').eq('org_id', user.orgId!)
        .inFilter('key', ['org.dupref_supervise_flow', 'org.dupref_supervisor_users']);
    final m = {for (final r in cfg as List) '${r['key']}': '${r['value'] ?? ''}'};
    if (m['org.dupref_supervise_flow'] != 'true') return 0;
    final isAdmin = user.role == WebUserRole.admin || user.role == WebUserRole.masterAdmin ||
        user.role == WebUserRole.superAdmin;
    final list = (m['org.dupref_supervisor_users'] ?? '').split(',').map((e) => e.trim()).toSet();
    if (!isAdmin && !list.contains(user.id)) return 0;
    final res = await client.from('duplicate_ref_events').select('id')
        .eq('org_id', user.orgId!).filter('supervised_at', 'is', null).limit(1000);
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

// Collections waiting for approval (Go Paperless). Counted for approvers and master admins only,
// and never your own entries unless you are the only approver. Drives the Receipt Vouchers badge.
final collectionApprovalPendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  try {
    final st = Map<String, dynamic>.from(await client.rpc('collection_approval_state', params: {'p_org': user.orgId}) as Map);
    if (st['on'] != true || (st['is_approver'] != true && st['can_manage'] != true)) return 0;
    var q = client.from('pending_collections').select('source_id').eq('org_id', user.orgId!).eq('approval_status', 'pending');
    if (st['is_approver'] == true && st['sole_approver'] != true) q = q.neq('collected_by_id', '${st['me']}');
    final res = await q.limit(2000);
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

// Cancelled receipt slips still to review (SQL 411c). Shown to whoever can
// open Reports → Receipt Books (gated by the menu's access check).
/// Phone changes waiting for this supervisor (Team → person → Devices).
final deviceChangePendingProvider = FutureProvider<Map<String, int>>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return const {};
  try {
    final res = await Supabase.instance.client.rpc('device_change_pending', params: {'p_org': user.orgId});
    return {
      for (final r in res as List) '${(r as Map)['user_id']}': (r['pending'] as num?)?.toInt() ?? 0,
    };
  } catch (_) {
    return const {};
  }
});

final receiptSlipPendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  try {
    final res = await Supabase.instance.client.from('receipt_slip_cancels').select('id')
        .eq('org_id', user.orgId!).filter('reviewed_at', 'is', null).limit(1000);
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

final paPendingApprovalCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  try {
    final res = await client
        .from('payment_advices')
        .select('id')
        .eq('org_id', user.orgId!)
        .eq('status', 'pending');
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

// Journal Vouchers awaiting action: unapproved (org.jv_approve_flow) and/or
// unsupervised (org.jv_supervise_flow). Admins only — they are the ones who act.
// Zero when both flows are off. Drives the Journal Vouchers + Financials badges.
final jvPendingCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final isAdmin = user.role == WebUserRole.admin || user.role == WebUserRole.masterAdmin ||
      user.role == WebUserRole.superAdmin;
  if (!isAdmin) return 0;
  final client = Supabase.instance.client;
  try {
    final cfgRows = await client.from('app_config').select('key,value')
        .eq('org_id', user.orgId!)
        .inFilter('key', ['org.jv_approve_flow', 'org.jv_supervise_flow']);
    final cfgM = {for (final r in cfgRows as List) r['key'] as String: (r['value']?.toString() ?? '')};
    final approveOn = cfgM['org.jv_approve_flow'] == 'true';
    final superviseOn = cfgM['org.jv_supervise_flow'] == 'true';
    if (!approveOn && !superviseOn) return 0;
    var total = 0;
    if (approveOn) {
      final res = await client.from('journal_entries').select('id')
          .eq('org_id', user.orgId!).eq('reference_type', 'jv')
          .neq('status', 'posted').eq('approval_status', 'pending');
      total += (res as List).length;
    }
    if (superviseOn) {
      final res = await client.from('journal_entries').select('id')
          .eq('org_id', user.orgId!).eq('reference_type', 'jv')
          .eq('status', 'posted').filter('supervised_at', 'is', null)
          .or('is_voided.is.null,is_voided.eq.false'); // voided JVs need no supervision
      total += (res as List).length;
    }
    return total;
  } catch (_) { return 0; }
});

/// Invoices awaiting admin review (review_status = 'pending'), gated by the
/// org.doc_review_flow toggle. One provider per invoice type so each menu item
/// gets its own badge; the parent menu sums them. Invalidated by the invoice
/// screens on send/approve/reject.
FutureProvider<int> _reviewPendingProvider(String table, String configKey, {bool byBranch = false}) => FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final String? branchId = byBranch ? (ref.watch(selectedBranchProvider)?['id'] as String?) : null;
  final client = Supabase.instance.client;
  try {
    final cfg = await client.from('app_config').select('value')
        .eq('org_id', user.orgId!).eq('key', configKey).maybeSingle();
    if ((cfg?['value'] as String?) != 'true') return 0;
    var q = client.from(table).select('id')
        .eq('org_id', user.orgId!).eq('review_status', 'pending');
    if (branchId != null) q = q.eq('branch_id', branchId);
    final res = await q;
    return (res as List).length;
  } catch (_) { return 0; }
});
final piReviewPendingProvider  = _reviewPendingProvider('purchase_invoices', 'org.doc_review_flow_pi', byBranch: true);
final priReviewPendingProvider = _reviewPendingProvider('purchase_return_invoices', 'org.doc_review_flow_pri');
final siReviewPendingProvider  = _reviewPendingProvider('sales_invoices', 'org.doc_review_flow_si', byBranch: true);

// Count of confirmed GRNs that are RECEIVED but not yet invoiced — i.e. awaiting
// a Purchase Invoice. Drives a pendency badge on Purchase Invoices (and the
// Purchase top-nav) so nobody forgets to invoice a received GRN.
//
// This deliberately mirrors the PI "New" picker query exactly (locked +
// received/partial/saved + branch scope) so the menu badge and the picker modal
// always agree. When a branch is selected we scope to it; with no branch we
// fall back to an org-wide count so the badge still means something.
final grnPendingInvoiceCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final branchId = ref.watch(selectedBranchProvider)?['id'] as String?;
  try {
    var q = Supabase.instance.client
        .from('purchase_grns')
        .select('id')
        .eq('org_id', user.orgId!)
        .eq('is_locked', true)
        .not('is_voided', 'is', true)
        .inFilter('status', ['received', 'partially_received', 'saved']);
    if (branchId != null) q = q.eq('branch_id', branchId);
    final res = await q;
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

// Count of received GRNs still awaiting admin supervision (non-blocking review
// layer), gated by org.grn_supervise_flow. Drives the GRN menu pendency badge.
final grnSupervisePendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final branchId = ref.watch(selectedBranchProvider)?['id'] as String?;
  final client = Supabase.instance.client;
  try {
    final cfg = await client.from('app_config').select('value')
        .eq('org_id', user.orgId!).eq('key', 'org.grn_supervise_flow').maybeSingle();
    if ((cfg?['value'] as String?) != 'true') return 0;
    final isAdmin = user.role == WebUserRole.admin || user.role == WebUserRole.masterAdmin;
    if (!isAdmin) return 0;
    var q = client.from('purchase_grns').select('id')
        .eq('org_id', user.orgId!)
        .filter('supervised_at', 'is', null)
        .not('is_voided', 'is', true)
        .neq('status', 'draft');
    if (branchId != null) q = q.eq('branch_id', branchId);
    final res = await q;
    return (res as List).length;
  } catch (_) { return 0; }
});

// Count of newly-created customers still awaiting admin supervision, gated by
// org.customer_supervise_flow. Drives the Customers menu pendency badge.
final customerSupervisePendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  try {
    // Org-level rows only (branch_id null): the Customers screen reads the same row, so the badge
    // and the screen always agree on whether supervision is switched on.
    final cfgRows = await client.from('app_config').select('key, value')
        .eq('org_id', user.orgId!).isFilter('branch_id', null)
        .inFilter('key', ['org.customer_supervise_flow', 'org.customer_edit_supervisor_users']);
    final cfg = {for (final r in cfgRows as List) '${r['key']}': '${r['value'] ?? ''}'};
    final isAdmin = user.role == WebUserRole.admin || user.role == WebUserRole.masterAdmin;
    int n = 0;
    if (cfg['org.customer_supervise_flow'] == 'true' && isAdmin) {
      final res = await client.from('customers').select('id')
          .eq('org_id', user.orgId!)
          .filter('supervised_at', 'is', null);
      n += (res as List).length;
    }
    // Customers with edits / field locations waiting for review.
    final editUsers = (cfg['org.customer_edit_supervisor_users'] ?? '').split(',').map((e) => e.trim()).toSet();
    if (isAdmin || editUsers.contains(user.id)) {
      try {
        final r = await client.from('customer_edit_reviews').select('customer_id')
            .eq('org_id', user.orgId!).eq('status', 'pending').limit(5000);
        n += {for (final x in r as List) x['customer_id']}.length;
      } catch (_) {}
    }
    // "Instant incentive customer" changes waiting for admin supervision (SQL 536).
    if (isAdmin) {
      try {
        final r = await client.from('customer_incentive_log').select('id')
            .eq('org_id', user.orgId!).filter('supervised_at', 'is', null).limit(5000);
        n += (r as List).length;
      } catch (_) {}
    }
    return n;
  } catch (_) { return 0; }
});

// Count of newly-created products still awaiting admin supervision, gated by
// org.product_supervise_flow. Drives the Inventory → Products pendency badge.
final productSupervisePendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  try {
    final cfg = await client.from('app_config').select('value')
        .eq('org_id', user.orgId!).eq('key', 'org.product_supervise_flow').maybeSingle();
    if ((cfg?['value'] as String?) != 'true') return 0;
    final isAdmin = user.role == WebUserRole.admin || user.role == WebUserRole.masterAdmin;
    if (!isAdmin) return 0;
    final res = await client.from('products').select('id')
        .eq('org_id', user.orgId!)
        .filter('supervised_at', 'is', null);
    return (res as List).length;
  } catch (_) { return 0; }
});

// BOM supervision counter (org.bom_supervise_flow): supervisors see BOMs waiting
// for a check; a creator sees their own BOMs that were rejected and need fixing.
final bomSupervisePendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  try {
    final cfgRows = await client.from('app_config').select('key,value')
        .eq('org_id', user.orgId!)
        .inFilter('key', ['org.bom_supervise_flow', 'org.bom_supervisor_users']);
    final cfgM = {for (final r in cfgRows as List) r['key'] as String: (r['value']?.toString() ?? '')};
    if (cfgM['org.bom_supervise_flow'] != 'true') return 0;
    // Only the supervisors picked in Admin Settings (admins are not included by default).
    final supervisorIds = (cfgM['org.bom_supervisor_users'] ?? '')
        .split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
    var total = 0;
    // Supervisors: BOMs waiting for a check (not rejected — those are with the creator).
    if (supervisorIds.contains(user.id)) {
      final res = await client.from('bom_headers').select('id')
          .eq('org_id', user.orgId!)
          .filter('supervised_at', 'is', null)
          .filter('rejected_at', 'is', null);
      total += (res as List).length;
    }
    // Creators: their own BOMs that were rejected and need fixing.
    final mine = await client.from('bom_headers').select('id')
        .eq('org_id', user.orgId!).eq('created_by', user.id)
        .filter('supervised_at', 'is', null)
        .not('rejected_at', 'is', null);
    total += (mine as List).length;
    return total;
  } catch (_) { return 0; }
});

// Count of Sales Invoices still awaiting admin supervision (non-blocking review
// layer), gated by org.si_supervise_flow. Drives the Sales Invoice menu badge.
final siSupervisePendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final branchId = ref.watch(selectedBranchProvider)?['id'] as String?;
  final client = Supabase.instance.client;
  try {
    final cfgRows = await client.from('app_config').select('key,value')
        .eq('org_id', user.orgId!)
        .inFilter('key', ['org.si_supervise_flow', 'org.si_supervisor_users']);
    final cfgM = {for (final r in cfgRows as List) r['key'] as String: (r['value'] as String? ?? '')};
    if (cfgM['org.si_supervise_flow'] != 'true') return 0;
    final isAdmin = user.role == WebUserRole.admin || user.role == WebUserRole.masterAdmin;
    final extraIds = (cfgM['org.si_supervisor_users'] ?? '')
        .split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
    if (!isAdmin && !extraIds.contains(user.id)) return 0;
    var q = client.from('sales_invoices').select('id')
        .eq('org_id', user.orgId!)
        .filter('supervised_at', 'is', null)
        .neq('is_voided', true);
    if (branchId != null) q = q.eq('branch_id', branchId);
    final res = await q;
    return (res as List).length;
  } catch (_) { return 0; }
});

// Admin review: sales orders that were short-closed and voided delivery orders that still wait for an
// admin to look at them. Not blocking: the action has already happened. Admins only.
bool _isAdminRole(WebUser? u) => u != null && (u.role == WebUserRole.admin || u.role == WebUserRole.masterAdmin || u.role == WebUserRole.superAdmin);

final soShortCloseReviewPendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null || !_isAdminRole(user)) return 0;
  final branchId = ref.watch(selectedBranchProvider)?['id'] as String?;
  try {
    var q = Supabase.instance.client.from('sales_orders').select('id')
        .eq('org_id', user.orgId!)
        .not('short_closed_at', 'is', null)
        .filter('short_close_reviewed_at', 'is', null);
    if (branchId != null) q = q.eq('branch_id', branchId);
    return ((await q) as List).length;
  } catch (_) { return 0; }
});

final doVoidReviewPendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null || !_isAdminRole(user)) return 0;
  final branchId = ref.watch(selectedBranchProvider)?['id'] as String?;
  try {
    var q = Supabase.instance.client.from('delivery_orders').select('id')
        .eq('org_id', user.orgId!)
        .eq('is_voided', true)
        .not('void_reason', 'is', null)
        .filter('void_reviewed_at', 'is', null);
    if (branchId != null) q = q.eq('branch_id', branchId);
    return ((await q) as List).length;
  } catch (_) { return 0; }
});

// Count of Delivery Orders still awaiting supervision (non-blocking review
// layer), gated by org.do_supervise_flow. Drives the Delivery Orders menu badge.
final doSupervisePendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final branchId = ref.watch(selectedBranchProvider)?['id'] as String?;
  final client = Supabase.instance.client;
  try {
    final cfgRows = await client.from('app_config').select('key,value')
        .eq('org_id', user.orgId!)
        .inFilter('key', ['org.do_supervise_flow', 'org.do_supervisor_users']);
    final cfgM = {for (final r in cfgRows as List) r['key'] as String: (r['value'] as String? ?? '')};
    if (cfgM['org.do_supervise_flow'] != 'true') return 0;
    final isAdmin = user.role == WebUserRole.admin || user.role == WebUserRole.masterAdmin;
    final extraIds = (cfgM['org.do_supervisor_users'] ?? '')
        .split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
    if (!isAdmin && !extraIds.contains(user.id)) return 0;
    var q = client.from('delivery_orders').select('id,is_voided')
        .eq('org_id', user.orgId!)
        .filter('supervised_at', 'is', null);
    if (branchId != null) q = q.eq('branch_id', branchId);
    final res = await q;
    return (res as List).where((r) => r['is_voided'] != true).length;
  } catch (_) { return 0; }
});

// Count of finalized Claim Processing Vouchers still awaiting supervision (non-blocking
// review layer), gated by org.claim_supervise_flow. Admins and the users picked in Admin
// Settings (org.claim_supervisor_users) see it. The claims list shows every claim in the
// org, so this counts the whole org too (the number always matches the list).
final claimSupervisePendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  try {
    final cfgRows = await client.from('app_config').select('key,value')
        .eq('org_id', user.orgId!)
        .inFilter('key', ['org.claim_supervise_flow', 'org.claim_supervisor_users']);
    final cfgM = {for (final r in cfgRows as List) r['key'] as String: (r['value'] as String? ?? '')};
    if (cfgM['org.claim_supervise_flow'] != 'true') return 0;
    final isAdmin = user.role == WebUserRole.admin || user.role == WebUserRole.masterAdmin;
    final extraIds = (cfgM['org.claim_supervisor_users'] ?? '')
        .split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
    if (!isAdmin && !extraIds.contains(user.id)) return 0;
    final res = await client.from('claim_vouchers').select('id')
        .eq('org_id', user.orgId!)
        .eq('status', 'posted')
        .filter('supervised_at', 'is', null);
    return (res as List).length;
  } catch (_) { return 0; }
});

// Stock counts needing the viewer: for approvers/admins every submitted count not posted yet (recount, supervisor or final decision);
// for a Storekeeper the lists they can count now.
final stockCountPendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  try {
    final r = await Supabase.instance.client.rpc('count_home_summary', params: {'p_org': user.orgId});
    if (r is! Map) return 0;
    return ((r['reviewer'] == true ? (r['pending'] ?? r['to_decide']) : r['open']) as num?)?.toInt() ?? 0;
  } catch (_) { return 0; }
});

// Damage Stock Vouchers needing the current user: awaiting approval (org.damage_approve_flow, for approvers)
// plus posted ones awaiting supervision (org.damage_supervise_flow, for supervisors). Whole org, like the list.
final damagePendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  try {
    final cfgRows = await client.from('app_config').select('key,value').eq('org_id', user.orgId!).inFilter('key', [
      'org.damage_approve_flow', 'org.damage_approvers', 'org.damage_supervise_flow', 'org.damage_supervisors']);
    final m = {for (final r in cfgRows as List) r['key'] as String: (r['value'] as String? ?? '')};
    final isAdmin = user.role == WebUserRole.admin || user.role == WebUserRole.masterAdmin || user.role == WebUserRole.superAdmin;
    Set<String> ids(String k) => (m[k] ?? '').split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
    var n = 0;
    if (m['org.damage_approve_flow'] == 'true' && (isAdmin || ids('org.damage_approvers').contains(user.id))) {
      final res = await client.from('damage_vouchers').select('id').eq('org_id', user.orgId!)
          .neq('status', 'posted').eq('approval_status', 'pending');
      n += (res as List).length;
    }
    if (m['org.damage_supervise_flow'] == 'true' && (isAdmin || ids('org.damage_supervisors').contains(user.id))) {
      final res = await client.from('damage_vouchers').select('id').eq('org_id', user.orgId!)
          .eq('status', 'posted').filter('supervised_at', 'is', null);
      n += (res as List).length;
    }
    return n;
  } catch (_) { return 0; }
});

// Count of Purchase Invoices still awaiting admin supervision, gated by
// org.pi_supervise_flow. Drives the Purchase Invoices menu badge.
final piSupervisePendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final branchId = ref.watch(selectedBranchProvider)?['id'] as String?;
  final client = Supabase.instance.client;
  try {
    final cfg = await client.from('app_config').select('value')
        .eq('org_id', user.orgId!).eq('key', 'org.pi_supervise_flow').maybeSingle();
    if ((cfg?['value'] as String?) != 'true') return 0;
    final isAdmin = user.role == WebUserRole.admin || user.role == WebUserRole.masterAdmin;
    if (!isAdmin) return 0;
    var q = client.from('purchase_invoices').select('id')
        .eq('org_id', user.orgId!)
        .not('is_voided', 'is', true)
        .filter('supervised_at', 'is', null);
    if (branchId != null) q = q.eq('branch_id', branchId);
    final res = await q;
    return (res as List).length;
  } catch (_) { return 0; }
});

// Count of Sales Return Invoices still awaiting admin supervision, gated by
// org.sri_supervise_flow. Drives the Sales Return Invoice menu badge.
final sriSupervisePendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final branchId = ref.watch(selectedBranchProvider)?['id'] as String?;
  final client = Supabase.instance.client;
  try {
    final cfg = await client.from('app_config').select('value')
        .eq('org_id', user.orgId!).eq('key', 'org.sri_supervise_flow').maybeSingle();
    if ((cfg?['value'] as String?) != 'true') return 0;
    final isAdmin = user.role == WebUserRole.admin || user.role == WebUserRole.masterAdmin;
    if (!isAdmin) return 0;
    var q = client.from('sales_return_invoices').select('id')
        .eq('org_id', user.orgId!)
        .filter('supervised_at', 'is', null)
        .neq('is_voided', true);
    if (branchId != null) q = q.eq('branch_id', branchId);
    final res = await q;
    return (res as List).length;
  } catch (_) { return 0; }
});

// Count of job cards awaiting acknowledgement (queued & not yet noted) for the
// current org, gated by org.job_ack_flow. Drives the Manufacturing → Job Card
// pendency badge. Invalidated by the Job Card screen on acknowledge + realtime.
final jobAckPendingCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  try {
    final cfg = await client.from('app_config').select('value')
        .eq('org_id', user.orgId!).eq('key', 'org.job_ack_flow').maybeSingle();
    if ((cfg?['value'] as String?) != 'true') return 0;
    final res = await client.from('job_cards').select('id')
        .eq('org_id', user.orgId!)
        .eq('status', 'queued')
        .filter('acknowledged_at', 'is', null);
    return (res as List).length;
  } catch (_) { return 0; }
});

// Accessible branch ids for the current user: erpUsers are limited to their
// assigned branches (erp_user_branches); every other role sees the whole org.
// Returns null to mean "all branches" (no scoping).
final userBranchIdsProvider = FutureProvider<Set<String>?>((ref) async {
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return <String>{};
  if (user.role != WebUserRole.erpUser) return null; // all branches
  try {
    final res = await Supabase.instance.client
        .from('erp_user_branches')
        .select('branch_id')
        .eq('user_id', user.id);
    return {for (final r in res as List) r['branch_id'] as String};
  } catch (_) {
    return <String>{};
  }
});

// Count of stock transfers awaiting acceptance (status 'in_transit') that touch
// a branch this user can see — either endpoint on the transfer. Drives the
// Inventory -> Stock Transfers pendency badge.
final transferPendingCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final branchIds = await ref.watch(userBranchIdsProvider.future);
  final client = Supabase.instance.client;
  try {
    final res = await client
        .from('stock_transfers')
        .select('id, from_branch_id, to_branch_id')
        .eq('org_id', user.orgId!)
        .eq('status', 'in_transit');
    if (branchIds == null) return (res as List).length; // sees all
    var n = 0;
    for (final t in res as List) {
      if (branchIds.contains(t['from_branch_id']) ||
          branchIds.contains(t['to_branch_id'])) {
        n++;
      }
    }
    return n;
  } catch (_) {
    return 0;
  }
});

// Count of stock transfers sent to a processor / off-site location whose stock
// is still out past its return-due date. Drives the "Out for Processing"
// pendency badge. Scoped to the sending (home) branch for branch users; org-wide
// for admins.
/// Samples that should have come back by now (Sales → Sample Report badge; SQL 562).
final sampleOverdueCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  try {
    final res = await Supabase.instance.client.rpc('sample_overdue_count', params: {'p_org': user.orgId});
    return (res as num?)?.toInt() ?? 0;
  } catch (_) {
    return 0;
  }
});

final processorOverdueCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final branchIds = await ref.watch(userBranchIdsProvider.future);
  try {
    final res = await Supabase.instance.client.rpc('rpc_processor_overdue_count',
        params: {
          'p_org': user.orgId,
          'p_branch_ids': branchIds?.toList(), // null = org-wide (admins)
        });
    return (res as num?)?.toInt() ?? 0;
  } catch (_) {
    return 0;
  }
});

// Count of products flagged by the Inventory Integrity check (missing cost,
// stock<>layers, negative or zero-cost layers). Drives the badge on the
// Inventory -> Inventory Integrity menu item so anyone with access can see at a
// glance that there are items to fix, without opening the report.
final inventoryIntegrityCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(heavyBadgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  // Exactly what the Integrity page shows: its Products count plus its
  // Documents count, both worked out by the same shared code.
  var n = 0;
  try {
    n += (await InventoryIntegrityData.products(client, user.orgId!)).length;
  } catch (_) {}
  try {
    n += (await InventoryIntegrityData.documentsThisYear(client, user.orgId!)).length;
  } catch (_) {}
  return n;
});

/// Count of field orders awaiting review (status 'submitted') for the org.
/// Drives the live nav badge on the Field Orders menu item. Invalidated by
/// erp_field_orders_screen on approve/reject and realtime arrival.
/// Discount policies waiting for an admin's approval (admins only).
final discountPendingCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final r = user.role;
  if (!(r == WebUserRole.admin || r == WebUserRole.masterAdmin || r == WebUserRole.superAdmin)) return 0;
  try {
    final res = await Supabase.instance.client
        .from('discount_policies')
        .select('id')
        .eq('org_id', user.orgId!)
        .eq('status', 'pending');
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

/// Return requests from salespeople waiting for the office.
final fieldReturnPendingCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  try {
    final res = await Supabase.instance.client
        .from('field_returns')
        .select('id')
        .eq('org_id', user.orgId!)
        .eq('status', 'submitted');
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

final fieldOrderPendingCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  try {
    final res = await client
        .from('field_orders')
        .select('id')
        .eq('org_id', user.orgId!)
        .eq('status', 'submitted');
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

/// Delivery-Order remark pendency: how many DOs have an unread internal remark
/// written by SOMEONE ELSE. It lights up the Delivery Orders menu + the Sales
/// nav badge so a colleague comes, reads the comment, and clicks "Read" (which
/// marks the DO's remarks read and clears this count). A user's own remark
/// never counts against them.
final doRemarkPendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = ref.watch(currentUserProvider);
  if (user == null || user.orgId == null) return 0;
  try {
    final res = await Supabase.instance.client
        .from('voucher_remarks')
        .select('voucher_id, user_id')
        .eq('org_id', user.orgId!)
        .eq('voucher_type', 'DO')
        .eq('is_read', false);
    final dos = <String>{};
    for (final r in res as List) {
      if (r['user_id'] == user.id) continue; // don't nag the author
      final v = r['voucher_id'];
      if (v != null) dos.add(v as String);
    }
    return dos.length;
  } catch (_) {
    return 0;
  }
});

/// GRN remark pendency: GRNs with an unread remark written by SOMEONE ELSE.
/// Lights up the GRN menu + Purchase nav badge until the user opens the GRN
/// and clicks "Read" on the remarks panel. Your own remarks never count.
final grnRemarkPendingProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = ref.watch(currentUserProvider);
  if (user == null || user.orgId == null) return 0;
  try {
    final res = await Supabase.instance.client
        .from('voucher_remarks')
        .select('voucher_id, user_id')
        .eq('org_id', user.orgId!)
        .eq('voucher_type', 'GRN')
        .eq('is_read', false);
    final grns = <String>{};
    for (final r in res as List) {
      if (r['user_id'] == user.id) continue;
      final v = r['voucher_id'];
      if (v != null) grns.add(v as String);
    }
    return grns.length;
  } catch (_) {
    return 0;
  }
});

/// Remark pendency for any other voucher type with an Internal Remarks panel:
/// vouchers that have an unread remark written by SOMEONE ELSE. Same rule as
/// the DO / GRN counters above — it stays until someone opens the voucher and
/// clicks "Read"; your own remarks never count against you.
FutureProvider<int> _remarkPendingProvider(String voucherType) => FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = ref.watch(currentUserProvider);
  if (user == null || user.orgId == null) return 0;
  try {
    final res = await Supabase.instance.client
        .from('voucher_remarks')
        .select('voucher_id, user_id')
        .eq('org_id', user.orgId!)
        .eq('voucher_type', voucherType)
        .eq('is_read', false)
        // From now on only: older remarks are history and never count.
        .gte('created_at', kRemarkPendencyStart.toIso8601String());
    final ids = <String>{};
    for (final r in res as List) {
      if (r['user_id'] == user.id) continue;
      final v = r['voucher_id'];
      if (v != null) ids.add('$v');
    }
    return ids.length;
  } catch (_) {
    return 0;
  }
});
final piRemarkPendingProvider = _remarkPendingProvider('PI');
final siRemarkPendingProvider = _remarkPendingProvider('SI');

/// Count of retailer orders awaiting review. A retailer order is a REQUEST in
/// its own table — nothing exists in sales_orders until staff approve it, which
/// is what stops a pending request being confirmed by accident from the Sales
/// Orders screen. Invalidated on approve/reject and on realtime arrival.
final retailerOrderPendingCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  final client = Supabase.instance.client;
  try {
    final res = await client
        .from('retailer_orders')
        .select('id')
        .eq('org_id', user.orgId!)
        .eq('status', 'submitted');
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

// Online-store orders waiting to be picked (Sales → Fulfillment badge).
final shopNewOrdersCountProvider = FutureProvider<int>((ref) async {
  await ref.watch(badgeGateProvider.future);
  final user = await ref.watch(authControllerProvider.future);
  if (user == null || user.orgId == null) return 0;
  try {
    final res = await Supabase.instance.client
        .from('shop_orders')
        .select('id')
        .eq('org_id', user.orgId!)
        .eq('status', 'new');
    return (res as List).length;
  } catch (_) {
    return 0;
  }
});

// ─── MainLayout ───────────────────────────────────────────────────────────────

// ─── Nav layout mode (top bar ↔ sidebar) ───────────────────────

enum NavLayout { top, side }

final navLayoutProvider = StateProvider<NavLayout>((ref) {
  final saved = html.window.localStorage['op_nav_layout'];
  return saved == 'side' ? NavLayout.side : NavLayout.top;
});

void _setNavLayout(WidgetRef ref, NavLayout layout) {
  ref.read(navLayoutProvider.notifier).state = layout;
  html.window.localStorage['op_nav_layout'] = layout == NavLayout.side ? 'side' : 'top';
}

Widget _navLayoutToggle(WidgetRef ref, NavLayout current) {
  final goingSide = current == NavLayout.top;
  return IconButton(
    tooltip: goingSide ? 'Switch to sidebar menu' : 'Switch to top bar menu',
    icon: Icon(goingSide ? Icons.view_sidebar_outlined : Icons.view_day_outlined,
        color: AppTheme.menuDim, size: 20),
    onPressed: () => _setNavLayout(ref, goingSide ? NavLayout.side : NavLayout.top),
  );
}

/// A person's own menu style ('classic' | 'rail' | 'launchpad'), or 'default' = follow the
/// organization. Stored per account (table user_menu_prefs) so it follows them everywhere.
final userMenuPickProvider = FutureProvider<String>((ref) async {
  final uid = Supabase.instance.client.auth.currentUser?.id;
  if (uid == null) return 'default';
  try {
    final r = await Supabase.instance.client.from('user_menu_prefs').select('menu_template').eq('user_id', uid).limit(1);
    if ((r as List).isEmpty) return 'default';
    final v = '${r.first['menu_template']}';
    return const ['classic', 'rail', 'launchpad', 'pinned', 'drawer', 'dock', 'tabs'].contains(v) ? v : 'default';
  } catch (_) {
    return 'default'; // table not created yet → organization default
  }
});

/// The menu style in effect: the person's own pick, else the organization default
/// (Admin Settings → Alternative menu template), else classic.
final menuTemplateProvider = FutureProvider<String>((ref) async {
  // Everything watched up front (only the org id, so it re-reads on an org switch and nothing else).
  final org = ref.watch(currentUserProvider.select((u) => u?.orgId));
  final pickAsync = ref.watch(userMenuPickProvider);
  final String pick = pickAsync.valueOrNull ?? (await ref.read(userMenuPickProvider.future));
  if (pick != 'default') return pick;
  if (org == null) return 'classic';
  try {
    final r = await Supabase.instance.client.from('app_config').select('key, value')
        .eq('org_id', org).or('key.eq.org.menu_rail,key.eq.org.menu_template').filter('branch_id', 'is', null);
    String? on, tpl;
    for (final row in (r as List)) {
      if (row['key'] == 'org.menu_rail') on = '${row['value']}'.trim();
      if (row['key'] == 'org.menu_template') tpl = '${row['value']}'.trim();
    }
    if (on != 'true') return 'classic';
    return const ['classic', 'rail', 'launchpad', 'pinned', 'drawer', 'dock', 'tabs'].contains(tpl) && tpl != 'classic' ? tpl! : 'rail';
  } catch (_) {
    return 'classic';
  }
});

/// A person's own menu colours (hex without #), or nulls for the standard navy. Table user_theme_prefs.
final menuColorsProvider = FutureProvider<Map<String, String?>>((ref) async {
  ref.watch(currentUserProvider.select((u) => u?.id)); // reload when a different person signs in
  final uid = Supabase.instance.client.auth.currentUser?.id;
  if (uid == null) return const {};
  try {
    final r = await Supabase.instance.client.from('user_theme_prefs').select('menu_bg,menu_text,menu_icon').eq('user_id', uid).limit(1);
    if ((r as List).isEmpty) return const {};
    return {'bg': r.first['menu_bg'] as String?, 'text': r.first['menu_text'] as String?, 'icon': r.first['menu_icon'] as String?};
  } catch (_) {
    return const {}; // table not created yet → standard colours
  }
});

Color? _hexColor(String? h) {
  if (h == null || !RegExp(r'^[0-9A-Fa-f]{6}$').hasMatch(h)) return null;
  return Color(int.parse('FF$h', radix: 16));
}

/// Launchpad: is the Apps screen open, and which module is drilled into (label) if any.
final launchOpenProvider = StateProvider<bool>((ref) => false);
final launchGroupProvider = StateProvider<String?>((ref) => null);

/// Which module's panel is open beside the icon rail (its label), or null.
final railOpenProvider = StateProvider<String?>((ref) => null);

/// The org's clock format (Admin Settings → 24-hour time), read once per org.
final orgTimeFormatProvider = FutureProvider<bool>((ref) async {
  final org = ref.watch(currentUserProvider)?.orgId;
  await OrgTimeFormat.load(org, force: true);
  return OrgTimeFormat.use24;
});

class MainLayout extends ConsumerStatefulWidget {
  final Widget child;
  const MainLayout({super.key, required this.child});

  @override
  ConsumerState<MainLayout> createState() => _MainLayoutState();
}

class _MainLayoutState extends ConsumerState<MainLayout> {
  bool _fullscreen = false;
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  String? _lastLoc;

  static const double kMobileBreakpoint = 768;

  @override
  void initState() {
    super.initState();
    html.document.addEventListener('fullscreenchange', _onFsChange);
    html.document.addEventListener('keydown', _onKeyDown, true);
  }

  @override
  void dispose() {
    html.document.removeEventListener('fullscreenchange', _onFsChange);
    html.document.removeEventListener('keydown', _onKeyDown, true);
    super.dispose();
  }

  bool _searchOpen = false;

  /// Ctrl+F (Windows/Linux) and Cmd+F (Mac) open the global search instead of the browser's find bar.
  void _onKeyDown(html.Event e) {
    if (e is! html.KeyboardEvent) return;
    final key = (e.key ?? '').toLowerCase();
    if (!(e.ctrlKey == true || e.metaKey == true) || e.altKey == true || e.shiftKey == true) return;
    if (key == 'f') {
      e.preventDefault();
      e.stopPropagation();
      _openSearch();
    } else if (key == 'm') {
      // Ctrl+M (Cmd+M is taken by macOS to minimise the window, so on a Mac use Ctrl+M): find a screen in any module.
      e.preventDefault();
      e.stopPropagation();
      _openScreenSearch();
    }
  }

  bool _screenSearchOpen = false;

  /// Every screen of every module the person may open (same permission rules as the menu).
  Future<void> _openScreenSearch() async {
    if (_screenSearchOpen || _searchOpen || !mounted || _fullscreen) return;
    final user = ref.read(authControllerProvider).valueOrNull;
    if (user == null) return;
    final location = GoRouterState.of(context).matchedLocation;
    final entries = _railEntries(_buildNavItems(context, ref, user, location));
    if (entries.isEmpty) return;
    _screenSearchOpen = true;
    try {
      await showDialog<void>(
        context: context,
        barrierColor: Colors.black54,
        builder: (ctx) => Align(
          alignment: const Alignment(0, -0.55),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 520, maxHeight: MediaQuery.of(ctx).size.height * 0.7),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Material(
                color: AppTheme.sidebarPanel,
                elevation: 18,
                borderRadius: BorderRadius.circular(14),
                clipBehavior: Clip.antiAlias,
                child: CallbackShortcuts(
                  bindings: {const SingleActivator(LogicalKeyboardKey.escape): () => Navigator.of(ctx).pop()},
                  child: _MenuFinder(
                    entries: entries,
                    location: location,
                    onClose: () { if (Navigator.of(ctx).canPop()) Navigator.of(ctx).pop(); },
                    hint: 'Go to a screen in any module  (↑ ↓ Tab, Enter, Esc)',
                    pad: const EdgeInsets.fromLTRB(14, 14, 14, 10),
                    normal: Padding(
                      padding: const EdgeInsets.fromLTRB(18, 6, 18, 20),
                      child: Text('Type part of a screen or module name, e.g. "ledger", "reimb", "stock".',
                          style: TextStyle(color: AppTheme.menuFaint, fontSize: 12.5)),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    } finally {
      _screenSearchOpen = false;
    }
  }

  Future<void> _openSearch() async {
    if (_searchOpen || _screenSearchOpen || !mounted || _fullscreen) return;
    final user = ref.read(authControllerProvider).valueOrNull;
    final oid = user?.orgId;
    if (oid == null) return;
    _searchOpen = true;
    try {
      await showGlobalSearch(context, orgId: oid, can: _showFn(ref, user));
    } finally {
      _searchOpen = false;
    }
  }

  void _onFsChange(html.Event _) {
    final fs = html.document.fullscreenElement != null;
    if (mounted && fs != _fullscreen) setState(() => _fullscreen = fs);
  }

  @override
  Widget build(BuildContext context) {
    final auth = ref.watch(authControllerProvider);
    // Times everywhere follow the org's clock format, so read it first.
    final timeFmt = ref.watch(orgTimeFormatProvider);
    final menuTpl = ref.watch(menuTemplateProvider); // so the menu doesn't flash classic → rail on load
    final menuCols = ref.watch(menuColorsProvider);
    final mc = menuCols.valueOrNull ?? const <String, String?>{};
    AppTheme.applyMenuColors(bg: _hexColor(mc['bg']), text: _hexColor(mc['text']), icon: _hexColor(mc['icon']));
    if (auth.isLoading || (timeFmt.isLoading && !timeFmt.hasValue) || (menuTpl.isLoading && !menuTpl.hasValue)
        || (menuCols.isLoading && !menuCols.hasValue)) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final user = auth.valueOrNull;

    // SOS kill switch: the moment lockdown goes active, drop every session that
    // isn't a master/super admin. Realtime-driven, so this fires within a second.
    ref.listen<AsyncValue<Map<String, dynamic>?>>(orgSosProvider, (prev, next) {
      final sos = next.valueOrNull;
      if (sos == null || sos['active'] != true) return;
      final r = user?.role;
      final exempt = r == WebUserRole.masterAdmin || r == WebUserRole.superAdmin;
      if (!exempt) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          ref.read(authControllerProvider.notifier).signOut();
        });
      }
    });

    // In browser full-screen, drop the app chrome (top bar / sidebar) entirely
    // so a wall display (e.g. the Attendance Board) shows only its own content.
    if (_fullscreen) {
      // Keep live counters + new-order pings working in full screen.
      return Scaffold(body: Stack(children: [widget.child, const GlobalBadgeSync(), const FloatingAlertsHost()]));
    }

    // ── Mobile: hamburger AppBar + slide-in Drawer (nav as inline expanders) ──
    final width = MediaQuery.of(context).size.width;
    if (width < kMobileBreakpoint) {
      // Close the drawer automatically after navigating to a new route.
      final loc = GoRouterState.of(context).matchedLocation;
      if (_lastLoc != null && _lastLoc != loc) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _scaffoldKey.currentState?.closeDrawer());
      }
      _lastLoc = loc;
      return Scaffold(
        key: _scaffoldKey,
        backgroundColor: AppTheme.background,
        appBar: AppBar(
          backgroundColor: AppTheme.sidebar,
          elevation: 0,
          iconTheme: IconThemeData(color: AppTheme.menuInk),
          titleSpacing: 0,
          title: InkWell(
            onTap: () => GoRouter.of(context).go('/dashboard'),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              const BrandLogo(size: 26),
              const SizedBox(width: 8),
              Text('Opstation', style: TextStyle(color: AppTheme.menuInk, fontWeight: FontWeight.w700, fontSize: 15)),
            ]),
          ),
          actions: [
            _searchButton(context, user, _showFn(ref, user)),
            const WebAttendanceButton(), const NotificationBell(), _userMenu(context, ref, user, const Offset(0, 8)),
            const SizedBox(width: 6),
          ],
        ),
        drawer: Drawer(
          backgroundColor: AppTheme.sidebar,
          child: SafeArea(child: _mobileDrawer(user)),
        ),
        body: Stack(children: [Column(children: [const OfflineBanner(), const TrialBanner(), Expanded(child: _withScreenGear(widget.child))]), const GlobalJobAlert(), const GlobalTransferAlert(), const GlobalPoRejectAlert(), const GlobalSosAlert(), const UserRemindersEngine(), const GlobalBadgeSync(), const FloatingAlertsHost(), const FirstLoginTour(), const StationMaster(), const SupportButtons()]),
      );
    }

    final layout = ref.watch(navLayoutProvider);
    final tpl = ref.watch(menuTemplateProvider).valueOrNull;
    final railOn = tpl == 'rail';
    if (layout == NavLayout.side && tpl == 'launchpad') {
      return Scaffold(
        body: Stack(children: [
          Column(children: [
            _LaunchTopBar(user: user),
            const OfflineBanner(), const TrialBanner(),
            Expanded(child: _withScreenGear(widget.child)),
          ]),
          _LaunchOverlay(user: user),
          const GlobalJobAlert(),
          const GlobalTransferAlert(), const GlobalPoRejectAlert(), const GlobalSosAlert(), const UserRemindersEngine(),
          const GlobalBadgeSync(), const FloatingAlertsHost(),
          const FirstLoginTour(),
          const StationMaster(),
          const SupportButtons(),
        ]),
      );
    }
    if (layout == NavLayout.side && tpl == 'pinned') {
      return Scaffold(
        body: Stack(children: [
          Row(children: [
            _RailNav(user: user, pinned: true),
            _PinnedPanel(user: user),
            Expanded(child: Column(children: [
              _RailTopBar(user: user),
              const OfflineBanner(), const TrialBanner(),
              Expanded(child: _withScreenGear(widget.child)),
            ])),
          ]),
          ..._globalOverlays(),
        ]),
      );
    }
    if (layout == NavLayout.side && tpl == 'drawer') {
      return Scaffold(
        body: Stack(children: [
          Column(children: [
            _SimpleTopBar(user: user, leading: _DrawerButton()),
            const OfflineBanner(), const TrialBanner(),
            Expanded(child: _withScreenGear(widget.child)),
          ]),
          _DrawerOverlay(user: user),
          ..._globalOverlays(),
        ]),
      );
    }
    if (layout == NavLayout.side && tpl == 'dock') {
      return Scaffold(
        body: Stack(children: [
          Column(children: [
            _SimpleTopBar(user: user, leading: Tooltip(
              message: 'Go to Dashboard',
              child: InkWell(
                onTap: () { ref.read(railOpenProvider.notifier).state = null; GoRouter.of(context).go('/dashboard'); },
                borderRadius: BorderRadius.circular(8),
                child: const Padding(padding: EdgeInsets.all(2), child: BrandLogo(size: 30)),
              ),
            )),
            const OfflineBanner(), const TrialBanner(),
            Expanded(child: Padding(padding: const EdgeInsets.only(bottom: 76), child: _withScreenGear(widget.child))),
          ]),
          _DockBar(user: user),
          ..._globalOverlays(),
        ]),
      );
    }
    if (layout == NavLayout.side && tpl == 'tabs') {
      return Scaffold(
        body: Stack(children: [
          Row(children: [
            _RailNav(user: user),
            Expanded(child: Column(children: [
              _RailTopBar(user: user),
              const _ScreenTabsBar(),
              const OfflineBanner(), const TrialBanner(),
              Expanded(child: _withScreenGear(widget.child)),
            ])),
          ]),
          _RailFlyout(user: user),
          ..._globalOverlays(),
        ]),
      );
    }
    if (layout == NavLayout.side && railOn) {
      return Scaffold(
        body: Stack(children: [
          Row(children: [
            _RailNav(user: user),
            Expanded(child: Column(children: [
              _RailTopBar(user: user),
              const OfflineBanner(), const TrialBanner(),
              Expanded(child: _withScreenGear(widget.child)),
            ])),
          ]),
          _RailFlyout(user: user),
          const GlobalJobAlert(),
          const GlobalTransferAlert(), const GlobalPoRejectAlert(), const GlobalSosAlert(), const UserRemindersEngine(),
          const GlobalBadgeSync(), const FloatingAlertsHost(),
          const FirstLoginTour(),
          const StationMaster(),
          const SupportButtons(),
        ]),
      );
    }
    if (layout == NavLayout.side) {
      return Scaffold(
        body: Stack(children: [
          Row(children: [
            _SideNav(user: user),
            Expanded(child: Column(children: [const OfflineBanner(), const TrialBanner(), Expanded(child: _withScreenGear(widget.child))])),
          ]),
          const GlobalJobAlert(),
          const GlobalTransferAlert(), const GlobalPoRejectAlert(), const GlobalSosAlert(), const UserRemindersEngine(),
          const GlobalBadgeSync(), const FloatingAlertsHost(),
          const FirstLoginTour(),
          const StationMaster(),
          const SupportButtons(),
        ]),
      );
    }
    return Scaffold(
      body: Stack(children: [
        Column(children: [
          _TopNav(user: user),
          const OfflineBanner(), const TrialBanner(),
          Expanded(child: _withScreenGear(widget.child)),
        ]),
        const GlobalJobAlert(),
        const GlobalTransferAlert(), const GlobalPoRejectAlert(), const GlobalSosAlert(), const UserRemindersEngine(),
        const GlobalBadgeSync(), const FloatingAlertsHost(),
        const FirstLoginTour(),
        const StationMaster(),
        const SupportButtons(),
      ]),
    );
  }

  // The screen's own settings gear (master admins, screens with settings),
  // floating in the bottom-left corner of the content area.
  Widget _withScreenGear(Widget child) => Stack(fit: StackFit.expand, children: [
        child,
        const Positioned(left: 16, bottom: 16, child: ScreenSettingsGear()),
      ]);

  // Drawer body — reuses the shared nav builder, so there is a single source of
  // truth for routes/permissions across top-bar, sidebar and mobile drawer.
  Widget _mobileDrawer(WebUser? user) {
    final location = GoRouterState.of(context).matchedLocation;
    final modules = ref.watch(orgModulesProvider).valueOrNull ?? {};
    final navItems = _buildNavItems(context, ref, user, location);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if ((user?.orgName ?? '').isNotEmpty)
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 12, 12, 10),
          child: Align(alignment: Alignment.centerLeft, child: _OrgSwitcher()),
        ),
      Divider(height: 1, color: AppTheme.menuLine),
      Expanded(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: navItems),
        ),
      ),
      Divider(height: 1, color: AppTheme.menuLine),
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
        child: Align(alignment: Alignment.centerLeft, child: _branchSelector(ref, modules)),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 10),
        child: Row(children: [
          const Spacer(),
          const WebAttendanceButton(), const NotificationBell(), _userMenu(context, ref, user, const Offset(0, 8)),
        ]),
      ),
    ]);
  }
}

// ─── Shared role-based nav builders (single source for both layouts) ───────

/// Same rule as the menu, for use outside build (e.g. sounds / pings):
/// can the signed-in user open this page right now?
bool canOpenRoute(WidgetRef ref, String route) {
  final user = ref.read(currentUserProvider);
  final modules = ref.read(orgModulesProvider).valueOrNull ?? {};
  final mod = kRouteToModule[route];
  if (mod != null && !modules.contains(mod)) return false;
  final r = user?.role;
  if (r == WebUserRole.admin || r == WebUserRole.masterAdmin || r == WebUserRole.superAdmin) return true;
  final access = ref.read(accessSyncProvider);
  if (access == null) return false;
  final branchId = ref.read(selectedBranchProvider)?['id'] as String?;
  return access.canAccessRouteAt(route, branchId);
}

bool Function(String) _showFn(WidgetRef ref, WebUser? user) {
  final modules = ref.watch(orgModulesProvider).valueOrNull ?? {};
  final access = ref.watch(accessSyncProvider);
  // Menus follow the ACTIVE branch: only grants valid at the selected branch
  // (or global grants) light up their menu items. Switching branch reshapes
  // the nav immediately.
  final branchId = ref.watch(selectedBranchProvider)?['id'] as String?;
  return (String route) {
    if (route == '/erp/onboarding') return true; // onboarding guide: visible to all
    // Module gate first, on the ORIGINAL route (so the processor tracker is held
    // behind the Manufacturing module, not stock-transfers' Inventory module).
    final mod = kRouteToModule[route];
    if (mod != null && !modules.contains(mod)) return false;
    final r = user?.role;
    final isAdminTier2 = r == WebUserRole.admin ||
        r == WebUserRole.masterAdmin || r == WebUserRole.superAdmin;
    if (isAdminTier2) return true;
    if (access == null) return false;
    return access.canAccessRouteAt(route, branchId);
  };
}

List<Widget> _buildNavItems(BuildContext context, WidgetRef ref, WebUser? user, String location) {
  final modules = ref.watch(orgModulesProvider).valueOrNull ?? {};
  final show = _showFn(ref, user);
  // A pendency count only counts when the user can open that page — otherwise
  // a parent menu showed a number for work the user can't even see.
  int gate(String route, int v) => show(route) ? v : 0;
  final crmOverdue = ref.watch(crmOverdueCountProvider).valueOrNull ?? 0;
  final supplierPending = gate('/crm/supplier-profile', ref.watch(supplierPendingCountProvider).valueOrNull ?? 0);
  final assetsDue = gate('/assets', ref.watch(assetsDueCountProvider).valueOrNull ?? 0);
  final assetSupervisePending = gate('/assets', (ref.watch(assetSupervisePendingProvider).valueOrNull ?? 0) +
      (ref.watch(assetSuggestionCountProvider).valueOrNull ?? 0));
  final facilityDue = gate('/facility', ref.watch(facilityDueCountProvider).valueOrNull ?? 0);
  final compDue = gate('/licences', ref.watch(complianceDueCountProvider).valueOrNull ?? 0);
  final reimbTodo = gate('/reimbursements', ref.watch(reimbTodoCountProvider).valueOrNull ?? 0);
  final poPending = gate('/erp/purchase', (ref.watch(poPendingApprovalCountProvider).valueOrNull ?? 0) +
      (ref.watch(poRejectedUnackedCountProvider).valueOrNull ?? 0) +
      (ref.watch(poCloseRequestCountProvider).valueOrNull ?? 0));
  final paPending = gate('/financials/payment-advice', ref.watch(paPendingApprovalCountProvider).valueOrNull ?? 0);
  final jvPending = gate('/financials/journal-vouchers', ref.watch(jvPendingCountProvider).valueOrNull ?? 0);
  final dupRefPending = gate('/financials/duplicate-references', ref.watch(dupRefPendingProvider).valueOrNull ?? 0);
  final crApprovalPending = gate('/erp/receipt-vouchers', ref.watch(collectionApprovalPendingProvider).valueOrNull ?? 0);
  final receiptSlipPending = gate('/reports/receipt-books', ref.watch(receiptSlipPendingProvider).valueOrNull ?? 0);
  final devicePending = gate('/team', (ref.watch(deviceChangePendingProvider).valueOrNull ?? const <String, int>{})
      .values.fold<int>(0, (a, b) => a + b));
  final piReviewPending = gate('/erp/purchase-invoices', ref.watch(piReviewPendingProvider).valueOrNull ?? 0);
  final grnPendingInvoice = gate('/erp/purchase-invoices', ref.watch(grnPendingInvoiceCountProvider).valueOrNull ?? 0);
  final priReviewPending = gate('/erp/purchase-return-vouchers', ref.watch(priReviewPendingProvider).valueOrNull ?? 0);
  final siReviewPending = gate('/erp/sales-invoices', ref.watch(siReviewPendingProvider).valueOrNull ?? 0);
  final fieldOrdersPending = gate('/erp/field-orders', ref.watch(fieldOrderPendingCountProvider).valueOrNull ?? 0);
  final fieldReturnsPending = gate('/erp/field-returns', ref.watch(fieldReturnPendingCountProvider).valueOrNull ?? 0);
  final discountPending = gate('/erp/discounts', ref.watch(discountPendingCountProvider).valueOrNull ?? 0);
  final retailerOrdersPending = gate('/erp/retailer-orders', ref.watch(retailerOrderPendingCountProvider).valueOrNull ?? 0);
  final shopNewOrders = gate('/erp/fulfillment', ref.watch(shopNewOrdersCountProvider).valueOrNull ?? 0);
  final doRemarkPending = gate('/erp/delivery-orders', ref.watch(doRemarkPendingProvider).valueOrNull ?? 0);
  final piRemarkPending = gate('/erp/purchase-invoices', ref.watch(piRemarkPendingProvider).valueOrNull ?? 0);
  final siRemarkPending = gate('/erp/sales-invoices', ref.watch(siRemarkPendingProvider).valueOrNull ?? 0);
  final doSupervisePending = gate('/erp/delivery-orders', (ref.watch(doSupervisePendingProvider).valueOrNull ?? 0) + (ref.watch(doVoidReviewPendingProvider).valueOrNull ?? 0));
  final soReviewPending = gate('/erp/sales', ref.watch(soShortCloseReviewPendingProvider).valueOrNull ?? 0);
  final grnSupervisePending = gate('/erp/grn', (ref.watch(grnSupervisePendingProvider).valueOrNull ?? 0) +
      (ref.watch(grnRemarkPendingProvider).valueOrNull ?? 0));
  final customerSupervisePending = gate('/customers', ref.watch(customerSupervisePendingProvider).valueOrNull ?? 0);
  final productSupervisePending = gate('/erp/products', ref.watch(productSupervisePendingProvider).valueOrNull ?? 0);
  final siSupervisePending = gate('/erp/sales-invoices', ref.watch(siSupervisePendingProvider).valueOrNull ?? 0);
  final sriSupervisePending = gate('/erp/sales-return-invoices', ref.watch(sriSupervisePendingProvider).valueOrNull ?? 0);
  final piSupervisePending = gate('/erp/purchase-invoices', ref.watch(piSupervisePendingProvider).valueOrNull ?? 0);
  final jobAckPending = gate('/manufacturing/job-card', ref.watch(jobAckPendingCountProvider).valueOrNull ?? 0);
  final bomSupervisePending = gate('/manufacturing/product-assembly', ref.watch(bomSupervisePendingProvider).valueOrNull ?? 0);
  final claimSupervisePending = gate('/manufacturing/claim-processing-voucher', ref.watch(claimSupervisePendingProvider).valueOrNull ?? 0);
  final damagePending = gate('/manufacturing/damage-stock-voucher', ref.watch(damagePendingProvider).valueOrNull ?? 0);
  final stockCountPending = gate('/erp/stock-counts', ref.watch(stockCountPendingProvider).valueOrNull ?? 0);
  final transferPending = gate('/erp/stock-transfers', ref.watch(transferPendingCountProvider).valueOrNull ?? 0);
  final sampleOverdue = gate('/erp/sample-report', ref.watch(sampleOverdueCountProvider).valueOrNull ?? 0);
  final processorOverduePending = gate('/erp/processor-tracker', ref.watch(processorOverdueCountProvider).valueOrNull ?? 0);
  final integrityCount = gate('/erp/inventory-integrity', ref.watch(inventoryIntegrityCountProvider).valueOrNull ?? 0);
  final attReviewPending = gate('/hr/attendance-review', ref.watch(attendanceReviewPendingCountProvider).valueOrNull ?? 0);
  final fleetDue = gate('/fleet', ref.watch(fleetAttentionCountProvider).valueOrNull ?? 0);
  final leavePending = gate('/hr/leave', ref.watch(leavePendingCountProvider).valueOrNull ?? 0);
  final empPending = gate('/hr/employees', ref.watch(employeePendingCountProvider).valueOrNull ?? 0);
  final targetsOn = ref.watch(customerTargetsEnabledProvider).valueOrNull ?? false;
  final batchTrackingOn = ref.watch(batchTrackingEnabledProvider).valueOrNull ?? false;

  final isAdminTier = user?.role == WebUserRole.admin || user?.role == WebUserRole.masterAdmin;
  final isDispatch = user?.role == WebUserRole.dispatchManager;
  final isAccountant = user?.role == WebUserRole.accountant;
  final isErpUser = user?.role == WebUserRole.erpUser;

    // ── ERP Inventory submenu ─────────────────────────────────────────────
    final invManage = <Widget>[
      if (show('/erp/products')) _menuItem(context, 'Products', Icons.inventory_2_outlined, '/erp/products', location, badge: productSupervisePending),
      if (show('/erp/spec-grids')) _menuItem(context, 'Spec Grids', Icons.grid_view_outlined, '/erp/spec-grids', location),
      if (show('/erp/product-classifications')) _menuItem(context, 'Product Classifications', Icons.label_outline, '/erp/product-classifications', location),
      if (show('/erp/stock')) _menuItem(context, 'Stock Levels', Icons.stacked_bar_chart_outlined, '/erp/stock', location),
      if (show('/erp/inventory-ledger')) _menuItem(context, 'Inventory Ledger', Icons.inventory_2_outlined, '/erp/inventory-ledger', location),
    ];
    final invMovements = <Widget>[
      if (show('/erp/opening-stock')) _menuItem(context, 'Opening Stock', Icons.open_in_new_outlined, '/erp/opening-stock', location),
      if (show('/erp/stock-transfers')) _menuItem(context, 'Stock Transfers', Icons.swap_horiz_outlined, '/erp/stock-transfers', location, badge: transferPending),
      if (show('/erp/processor-tracker')) _menuItem(context, 'Out for Processing', Icons.factory_outlined, '/erp/processor-tracker', location, badge: processorOverduePending),
      if (show('/erp/processor-jobwork')) _menuItem(context, 'Processor Job-work', Icons.precision_manufacturing_outlined, '/erp/processor-jobwork', location),
      if (show('/erp/stock-adjustment')) _menuItem(context, 'Stock Adjustment', Icons.tune_outlined, '/erp/stock-adjustment', location),
      if (show('/erp/stock-counts')) _menuItem(context, 'Stock Counts', Icons.fact_check_outlined, '/erp/stock-counts', location, badge: stockCountPending),
    ];
    final invReports = <Widget>[
      if (show('/erp/item-lookup')) _menuItem(context, 'Item Lookup', Icons.qr_code_scanner, '/erp/item-lookup', location),
      if (show('/manufacturing/label-printing')) _menuItem(context, 'Label Printing', Icons.label_outline, '/manufacturing/label-printing', location),
      if (show('/erp/low-stock-report')) _menuItem(context, 'Low Stock Report', Icons.warning_amber_outlined, '/erp/low-stock-report', location),
      if (show('/erp/stock-value-report')) _menuItem(context, 'Stock Value Report', Icons.payments_outlined, '/erp/stock-value-report', location),
      if (show('/erp/stock-balance-report')) _menuItem(context, 'Stock Balance Report', Icons.inventory_outlined, '/erp/stock-balance-report', location),
      if (show('/erp/stock-aging-report')) _menuItem(context, 'Stock Aging Report', Icons.hourglass_bottom_outlined, '/erp/stock-aging-report', location),
      if (batchTrackingOn && show('/erp/batch-tracking')) _menuItem(context, 'Batch Tracking', Icons.qr_code_2_outlined, '/erp/batch-tracking', location),
      if (show('/erp/inventory-integrity')) _menuItem(context, 'Inventory Integrity', Icons.rule_outlined, '/erp/inventory-integrity', location, badge: integrityCount),
      if (show('/erp/purchase-variance')) _menuItem(context, 'Purchase Price Variance', Icons.trending_up_outlined, '/erp/purchase-variance', location),
      if (show('/erp/demand-plan')) _menuItem(context, 'Demand Planner', Icons.insights_outlined, '/erp/demand-plan', location),
      if (show('/erp/price-list')) _menuItem(context, 'Price List Generator', Icons.sell_outlined, '/erp/price-list', location),
      if (show('/erp/discounts')) _menuItem(context, 'Discount Policies', Icons.percent_outlined, '/erp/discounts', location, badge: discountPending),
    ];
    final inventoryItems = <Widget>[
      if (modules.contains('inventory')) ...[
        ...invManage,
        if (invMovements.isNotEmpty) _menuLabel('Movements'),
        ...invMovements,
        if (invReports.isNotEmpty) _menuLabel('Reports'),
        ...invReports,
      ],
    ];

    // ── Per-section item lists ───────────────────────────────────────────
    final purDocs = <Widget>[
      if (show('/erp/suppliers')) _menuItem(context, 'Suppliers',               Icons.people_outline,            '/erp/suppliers',                location),
      if (show('/erp/purchase')) _menuItem(context, 'Purchase Orders',          Icons.shopping_cart_outlined,     '/erp/purchase',                 location, badge: poPending),
      if (show('/erp/grn')) _menuItem(context, 'Goods Receipt Note (GRN)', Icons.move_to_inbox_outlined,     '/erp/grn',                      location, badge: grnSupervisePending),
      if (show('/erp/purchase-invoices')) _menuItem(context, 'Purchase Invoices',        Icons.receipt_outlined,           '/erp/purchase-invoices',        location, badge: piReviewPending + grnPendingInvoice + piSupervisePending + piRemarkPending),
    ];
    final purReturns = <Widget>[
      if (show('/erp/purchase-returns')) _menuItem(context, 'Purchase Return Notes',    Icons.assignment_return_outlined, '/erp/purchase-returns',         location),
      if (show('/erp/purchase-return-vouchers')) _menuItem(context, 'Purchase Return Invoices', Icons.description_outlined,       '/erp/purchase-return-vouchers', location, badge: priReviewPending),
    ];
    final purLedgersReports = <Widget>[
      if (show('/erp/supplier-ledger')) _menuItem(context, 'Supplier Ledger', Icons.people_outline, '/erp/supplier-ledger', location),
      if (show('/erp/supplier-aging')) _menuItem(context, 'Supplier Aging', Icons.hourglass_bottom_outlined, '/erp/supplier-aging', location),
      if (show('/erp/purchase-report')) _menuItem(context, 'Purchase Report', Icons.summarize_outlined, '/erp/purchase-report', location),
      if (show('/erp/pending-po-items')) _menuItem(context, 'Pending PO Items', Icons.pending_actions_outlined, '/erp/pending-po-items', location),
      if (show('/erp/supplier-balance-report')) _menuItem(context, 'Supplier Balance Report', Icons.account_balance_outlined, '/erp/supplier-balance-report', location),
    ];
    final purchaseItems = <Widget>[
      if (modules.contains('purchase')) ...[
        if (show('/erp/purchase-dashboard')) _menuItem(context, 'Purchase Dashboard', Icons.dashboard_outlined, '/erp/purchase-dashboard', location, emphasize: true),
        ...purDocs,
        if (purReturns.isNotEmpty) _menuLabel('Returns'),
        ...purReturns,
        if (purLedgersReports.isNotEmpty) _menuLabel('Ledgers & Reports'),
        ...purLedgersReports,
      ],
    ];

    final salesDocs = <Widget>[
      if (show('/customers')) _menuItem(context, 'Customers',             Icons.store_outlined,             '/customers',                 location, badge: customerSupervisePending),
      if (show('/erp/quotation')) _menuItem(context, 'Quotation',            Icons.request_quote_outlined,     '/erp/quotation',             location),
      if (show('/erp/sales')) _menuItem(context, 'Sales Orders',         Icons.receipt_long_outlined,      '/erp/sales',                 location, badge: soReviewPending),
      if (show('/erp/pdf-import')) _menuItem(context, 'Import from PDF',     Icons.upload_file_outlined,       '/erp/pdf-import',            location),
      if (show('/erp/field-orders')) _menuItem(context, 'Field Orders',         Icons.tablet_android_outlined,    '/erp/field-orders',          location, badge: fieldOrdersPending),
      if (show('/erp/retailer-orders')) _menuItem(context, 'Retailer Orders',      Icons.storefront_outlined,        '/erp/retailer-orders',       location, badge: retailerOrdersPending),
      if (show('/erp/fulfillment')) _menuItem(context, 'Fulfillment',          Icons.local_shipping_outlined,    '/erp/fulfillment',           location, badge: shopNewOrders),
      if (show('/erp/delivery-orders')) _menuItem(context, 'Delivery Orders',       Icons.local_shipping_outlined,    '/erp/delivery-orders',       location, badge: doRemarkPending + doSupervisePending),
      if (show('/erp/sales-invoices')) _menuItem(context, 'Sales Invoices',        Icons.receipt_outlined,           '/erp/sales-invoices',        location, badge: siReviewPending + siSupervisePending + siRemarkPending),
      if (show('/erp/sample-issuance')) _menuItem(context, 'Sample Issuance',      Icons.outbox_outlined,            '/erp/sample-issuance',       location),
      if (show('/erp/schemes')) _menuItem(context, 'Schemes & Offers',      Icons.local_offer_outlined,       '/erp/schemes',               location),
      if (show('/erp/npl') && (ref.watch(nplEnabledProvider).valueOrNull ?? false)) _menuItem(context, 'New Product Launch',  Icons.rocket_launch_outlined,     '/erp/npl',                   location),
    ];
    final salesReturns = <Widget>[
      if (show('/erp/field-returns')) _menuItem(context, 'Field Returns',         Icons.assignment_return_outlined, '/erp/field-returns',         location, badge: fieldReturnsPending),
      if (show('/erp/sales-returns')) _menuItem(context, 'Sales Return Notes',    Icons.assignment_return_outlined, '/erp/sales-returns',         location),
      if (show('/erp/sales-return-invoices')) _menuItem(context, 'Sales Return Invoices', Icons.receipt_long_outlined,      '/erp/sales-return-invoices', location, badge: sriSupervisePending),
    ];
    final salesLedgersReports = <Widget>[
      if (show('/erp/customer-ledger')) _menuItem(context, 'Customer Ledger', Icons.store_outlined, '/erp/customer-ledger', location),
      if (show('/erp/customer-aging')) _menuItem(context, 'Customer Aging', Icons.hourglass_bottom_outlined, '/erp/customer-aging', location),
      if (show('/erp/customer-balance-report')) _menuItem(context, 'Customer Balance Report', Icons.account_balance_wallet_outlined, '/erp/customer-balance-report', location),
      if (show('/erp/sales-report')) _menuItem(context, 'Sales Report',         Icons.assessment_outlined,        '/erp/sales-report',          location),
      if (show('/erp/sale-vs-recovery')) _menuItem(context, 'Sale vs Recovery', Icons.compare_arrows_outlined, '/erp/sale-vs-recovery', location),
      if (show('/erp/incentive-schemes')) _menuItem(context, 'Incentive Programs',  Icons.emoji_events_outlined,      '/erp/incentive-schemes',    location),
      if (show('/erp/dealer-incentive-report')) _menuItem(context, 'Dealer Incentive Report',  Icons.emoji_events_outlined,      '/erp/dealer-incentive-report',    location),
      if (show('/erp/post-incentives')) _menuItem(context, 'Post Incentives',  Icons.price_check_outlined,      '/erp/post-incentives',    location),
      if (show('/erp/sales-return-report')) _menuItem(context, 'Sales Return Report',  Icons.summarize_outlined,         '/erp/sales-return-report',    location),
      if (show('/erp/sample-report')) _menuItem(context, 'Sample Report',  Icons.inventory_2_outlined,         '/erp/sample-report',    location, badge: sampleOverdue),
      if (show('/erp/dispatch-summary')) _menuItem(context, 'Dispatch Summary',     Icons.local_shipping_outlined,    '/erp/dispatch-summary',       location),
      if (show('/erp/schemes-report')) _menuItem(context, 'Scheme Performance',   Icons.local_offer_outlined,       '/erp/schemes-report',         location),
      if (show('/erp/scheme-vouchers-report')) _menuItem(context, 'Scheme Vouchers Report',   Icons.fact_check_outlined,       '/erp/scheme-vouchers-report',         location),
      if (show('/erp/balance-alert-overrides')) _menuItem(context, 'Balance Alert Overrides', Icons.shield_outlined, '/erp/balance-alert-overrides', location),
    ];
    final salesItems = <Widget>[
      if (modules.contains('sales')) ...[
        if (show('/erp/sales-dashboard')) _menuItem(context, 'Sales Dashboard', Icons.dashboard_outlined, '/erp/sales-dashboard', location, emphasize: true),
        ...salesDocs,
        if (salesReturns.isNotEmpty) _menuLabel('Returns'),
        ...salesReturns,
        if (salesLedgersReports.isNotEmpty)
          _CollapsibleMenuGroup(label: 'Ledgers & Reports', icon: Icons.insights_outlined, location: location, items: salesLedgersReports, paths: const [
            '/erp/customer-ledger', '/erp/customer-aging', '/erp/customer-balance-report', '/erp/sales-report', '/erp/sale-vs-recovery',
            '/erp/incentive-schemes', '/erp/dealer-incentive-report', '/erp/post-incentives', '/erp/sales-return-report', '/erp/dispatch-summary',
            '/erp/schemes-report', '/erp/scheme-vouchers-report', '/erp/balance-alert-overrides', '/erp/sample-report',
          ]),
      ],
    ];

    final posMain = <Widget>[
      if (show('/erp/pos')) _menuItem(context, 'POS',         Icons.storefront_outlined, '/erp/pos',         location),
      if (show('/erp/pos-catalog')) _menuItem(context, 'POS Catalog',    Icons.list_alt_outlined,     '/erp/pos-catalog',           location),
    ];
    final posSetup = <Widget>[
      if (show('/erp/pos-config')) _menuItem(context, 'Configuration', Icons.tune_outlined, '/erp/pos-config', location),
      if (show('/erp/promoters')) _menuItem(context, 'Promoters', Icons.badge_outlined, '/erp/promoters', location),
      if (show('/erp/promoter-ledger')) _menuItem(context, 'Promoter Ledger', Icons.account_balance_wallet_outlined, '/erp/promoter-ledger', location),
      if (show('/erp/pos-expense-management')) _menuItem(context, 'Expense Management',  Icons.receipt_outlined,          '/erp/pos-expense-management',  location),
    ];
    final posReports = <Widget>[
      if (show('/erp/pos-customer-history')) _menuItem(context, 'Customer History', Icons.manage_accounts_outlined, '/erp/pos-customer-history', location),
      if (show('/erp/pos-held-bills')) _menuItem(context, 'Bills on Hold',       Icons.pause_circle_outlined,    '/erp/pos-held-bills',          location),
    ];
    final posItems = <Widget>[
      if (modules.contains('pos')) ...[
        ...posMain,
        if (posSetup.isNotEmpty) _menuLabel('Setup'),
        ...posSetup,
        if (posReports.isNotEmpty) _menuLabel('Reports'),
        ...posReports,
      ],
    ];

    // Reports section items — gated per-user via show() like every other menu.
    final repAnalysis = <Widget>[
      if (show('/reports/collections')) _menuItem(context, 'Collection Report', Icons.payments_outlined, '/reports/collections', location),
    if (show('/reports/margin')) _menuItem(context, 'Margin Report', Icons.trending_up, '/reports/margin', location),
      if (show('/reports/skipped-receipts')) _menuItem(context, 'Skipped Receipts Report', Icons.receipt_long_outlined, '/reports/skipped-receipts', location),
      if (show('/reports/receipt-books')) _menuItem(context, 'Receipt Books', Icons.menu_book_outlined, '/reports/receipt-books', location, badge: receiptSlipPending),
    ];
    final reportItems = <Widget>[
      if (show('/reports/center')) _menuItem(context, 'Reports Center', Icons.grid_view_outlined, '/reports/center', location),
      if (repAnalysis.isNotEmpty) _menuLabel('Analysis'),
      ...repAnalysis,
    ];

    // Top-level production items (non-voucher)
    final mfgTopItems = <Widget>[
      if (show('/manufacturing/production-floor')) _menuItem(context, 'Production Floor', Icons.dashboard_outlined, '/manufacturing/production-floor', location),
      if (show('/manufacturing/production-plan')) _menuItem(context, 'Production Material Planner', Icons.account_tree_outlined, '/manufacturing/production-plan', location),
      if (show('/manufacturing/job-card')) _menuItem(context, 'Job Card', Icons.assignment_outlined, '/manufacturing/job-card', location, badge: jobAckPending),
      if (show('/manufacturing/qc-checkpoints')) _menuItem(context, 'QC Checkpoints', Icons.fact_check_outlined, '/manufacturing/qc-checkpoints', location),
      if (show('/manufacturing/qc-station')) _menuItem(context, 'QC Station', Icons.checklist_outlined, '/manufacturing/qc-station', location),
      if (show('/manufacturing/job-kiosk')) _menuItem(context, 'Job Kiosk', Icons.qr_code_scanner_outlined, '/manufacturing/job-kiosk', location),
      if (show('/manufacturing/duty-roster')) _menuItem(context, 'Duty Roster', Icons.badge_outlined, '/manufacturing/duty-roster', location),
      if (show('/manufacturing/label-printing')) _menuItem(context, 'Label Printing', Icons.label_outline, '/manufacturing/label-printing', location),
    ];
    final mfgVoucherItems = <Widget>[
      if (show('/manufacturing/product-assembly')) _menuItem(context, 'Product Assembly (BOM)', Icons.account_tree_outlined, '/manufacturing/product-assembly', location, badge: bomSupervisePending),
      if (show('/manufacturing/quick-costing')) _menuItem(context, 'Quick Costing', Icons.calculate_outlined, '/manufacturing/quick-costing', location),
      if (show('/manufacturing/production-voucher')) _menuItem(context, 'Production Voucher', Icons.precision_manufacturing_outlined, '/manufacturing/production-voucher', location),
      if (show('/manufacturing/damage-stock-voucher')) _menuItem(context, 'Damage Stock Voucher', Icons.report_gmailerrorred_outlined, '/manufacturing/damage-stock-voucher', location, badge: damagePending),
      if (show('/manufacturing/production-inverse-voucher')) _menuItem(context, 'Production Inverse Voucher', Icons.undo_outlined, '/manufacturing/production-inverse-voucher', location),
      if (show('/manufacturing/claim-processing-voucher')) _menuItem(context, 'Claim Processing Voucher', Icons.assignment_return_outlined, '/manufacturing/claim-processing-voucher', location, badge: claimSupervisePending),
    ];
    final mfgReportItems = <Widget>[
      if (show('/manufacturing/production-report')) _menuItem(context, 'Production Report', Icons.factory_outlined, '/manufacturing/production-report', location),
      if (show('/manufacturing/production-waste-report')) _menuItem(context, 'Production Waste Report', Icons.recycling_outlined, '/manufacturing/production-waste-report', location),
      if (show('/manufacturing/overheads-summary')) _menuItem(context, 'Overheads Summary', Icons.summarize_outlined, '/manufacturing/overheads-summary', location),
      if (show('/erp/fg-without-bom')) _menuItem(context, 'Goods without BOM', Icons.account_tree_outlined, '/erp/fg-without-bom', location),
    ];
    final manufacturingItems = <Widget>[
      ...mfgTopItems,
      if (mfgVoucherItems.isNotEmpty) _menuLabel('Voucher'),
      ...mfgVoucherItems,
      if (mfgReportItems.isNotEmpty) _menuLabel('Reports'),
      ...mfgReportItems,
    ];

    final hrDirectory = <Widget>[
      if (show('/hr/employees')) _menuItem(context, 'Employee Directory', Icons.groups_outlined, '/hr/employees', location, badge: empPending),
      if (show('/hr/setup')) _menuItem(context, 'HR Setup', Icons.tune_outlined, '/hr/setup', location),
    ];
    final hrAttendance = <Widget>[
      if (show('/hr/attendance')) _menuItem(context, 'Attendance', Icons.fact_check_outlined, '/hr/attendance', location),
      if (show('/hr/attendance-review')) _menuItem(context, 'Attendance Review', Icons.pending_actions_outlined, '/hr/attendance-review', location, badge: attReviewPending),
      if (show('/hr/attendance-kiosk')) _menuItem(context, 'Attendance Kiosk', Icons.qr_code_scanner_outlined, '/hr/attendance-kiosk', location),
      if (show('/hr/attendance-board')) _menuItem(context, 'Attendance Board', Icons.grid_view_outlined, '/hr/attendance-board', location),
      if (show('/hr/closing-reports')) _menuItem(context, 'Closing Reports', Icons.assignment_turned_in_outlined, '/hr/closing-reports', location),
    ];
    final hrLeave = <Widget>[
      if (show('/hr/leave')) _menuItem(context, 'Leave', Icons.beach_access_outlined, '/hr/leave', location, badge: leavePending),
      if (show('/hr/payroll')) _menuItem(context, 'Payroll', Icons.payments_outlined, '/hr/payroll', location),
    ];
    final hrItems = <Widget>[
      ...hrDirectory,
      if (hrAttendance.isNotEmpty) _menuLabel('Attendance'),
      ...hrAttendance,
      if (hrLeave.isNotEmpty) _menuLabel('Leave'),
      ...hrLeave,
    ];

    final finSetup = <Widget>[
      if (show('/erp/chart-of-accounts')) _menuItem(context, 'Chart of Accounts',  Icons.account_tree_outlined,    '/erp/chart-of-accounts',          location),
    ];
    final finVouchers = <Widget>[
      if (show('/financials/journal-vouchers')) _menuItem(context, 'Journal Vouchers',   Icons.edit_note_outlined,          '/financials/journal-vouchers',    location, badge: jvPending),
      if (show('/financials/opening-journal')) _menuItem(context, 'Opening Journal', Icons.flag_outlined, '/financials/opening-journal', location),
      if (show('/erp/payment-vouchers')) _menuItem(context, 'Payment Vouchers', Icons.receipt_long_outlined, '/erp/payment-vouchers', location),
      if (show('/erp/receipt-vouchers')) _menuItem(context, 'Receipt Vouchers', Icons.payments_outlined,     '/erp/receipt-vouchers',      location, badge: crApprovalPending),
      if (show('/erp/pdc-voucher')) _menuItem(context, 'PDC Voucher', Icons.account_balance_wallet_outlined, '/erp/pdc-voucher', location),
      if (show('/financials/payment-advice')) _menuItem(context, 'Payment Advice', Icons.request_quote_outlined, '/financials/payment-advice', location, badge: paPending),
      if (show('/financials/investors')) _menuItem(context, 'Investors', Icons.handshake_outlined, '/financials/investors', location),
      if (show('/financials/duplicate-references')) _menuItem(context, 'Duplicate References', Icons.content_copy_outlined, '/financials/duplicate-references', location, badge: dupRefPending),
    ];
    final finReports = <Widget>[
      if (show('/financials/trial-balance')) _menuItem(context, 'Trial Balance',    Icons.account_balance_outlined, '/financials/trial-balance',  location),
      if (show('/financials/account-activity')) _menuItem(context, 'Account Activity', Icons.receipt_long_outlined, '/financials/account-activity', location),
      if (show('/financials/cash-book')) _menuItem(context, 'Cash Book Report', Icons.menu_book_outlined, '/financials/cash-book', location),
      if (show('/financials/profit-loss')) _menuItem(context, 'Profit & Loss',    Icons.trending_up_outlined,     '/financials/profit-loss',    location),
      if (show('/financials/balance-sheet')) _menuItem(context, 'Balance Sheet',    Icons.balance_outlined,         '/financials/balance-sheet',  location),
    ];
    final financialItems = <Widget>[
      ...finSetup,
      if (finVouchers.isNotEmpty) _menuLabel('Vouchers'),
      ...finVouchers,
      if (finReports.isNotEmpty) _menuLabel('Reports'),
      ...finReports,
    ];

    final erpAdminItems = <Widget>[
      if (user?.role == WebUserRole.masterAdmin || user?.role == WebUserRole.admin)
        _menuItem(context, 'Super Summary', Icons.summarize_outlined, '/erp/super-summary', location),
      if (user?.role == WebUserRole.masterAdmin || user?.role == WebUserRole.admin)
        _menuItem(context, 'ERP Users', Icons.manage_accounts_outlined, '/erp/users', location),
      if (user?.role == WebUserRole.masterAdmin || user?.role == WebUserRole.admin)
        _menuItem(context, 'Audit Trail', Icons.history_toggle_off_outlined, '/erp/audit-log', location),
      if (user?.role == WebUserRole.masterAdmin || user?.role == WebUserRole.admin)
        _menuItem(context, 'Admin Settings', Icons.admin_panel_settings_outlined, '/erp/admin-settings', location),
      if (user?.role == WebUserRole.masterAdmin || user?.role == WebUserRole.admin)
        _menuItem(context, 'AI Connector', Icons.smart_toy_outlined, '/erp/ai-connector', location),
      if (user?.role == WebUserRole.masterAdmin)
        _menuItem(context, 'Account Linking', Icons.hub_outlined, '/account-linking', location),
    ];

    // Legacy combined list (still used for isNotEmpty guards)
    // Everything an erpUser can possibly see — used to decide whether their nav
    // renders at all. MUST include every section splitErpMenus() can show:
    // reportItems was missing here, so a user whose only grant was a report
    // (e.g. report.skipped_receipts_report.view) got a completely empty menu.
    final erpMenuItems = <Widget>[
      ...inventoryItems, ...purchaseItems, ...salesItems, ...posItems,
      ...reportItems, ...financialItems, ...manufacturingItems, ...hrItems,
      ...erpAdminItems,
    ];

    List<Widget> splitErpMenus() => [
      if (_hasItems(inventoryItems))
        _navMenu(context, 'Inventory', Icons.inventory_2_outlined, location,
          ['/erp/products', '/erp/spec-grids', '/erp/stock', '/erp/low-stock-report', '/erp/stock-value-report',
           '/erp/stock-balance-report', '/erp/stock-aging-report', '/erp/inventory-integrity', '/erp/batch-tracking', '/erp/purchase-variance',
           '/erp/product-classifications', '/erp/opening-stock', '/erp/stock-transfers', '/erp/stock-adjustment', '/erp/stock-counts', '/erp/item-lookup', '/manufacturing/label-printing', '/erp/inventory-ledger', '/erp/demand-plan', '/erp/price-list', '/erp/discounts'],
          _trimDividers(inventoryItems), badge: transferPending + integrityCount + productSupervisePending + discountPending + processorOverduePending + stockCountPending),
      if (_hasItems(purchaseItems))
        _navMenu(context, 'Purchase', Icons.shopping_cart_outlined, location,
          ['/erp/suppliers', '/erp/purchase', '/erp/grn', '/erp/purchase-invoices',
           '/erp/purchase-returns', '/erp/purchase-return-vouchers', '/erp/payment-vouchers', '/erp/purchase-report', '/erp/pending-po-items',
           '/erp/supplier-ledger', '/erp/supplier-aging', '/erp/supplier-balance-report'],
          _trimDividers(purchaseItems), badge: poPending + piReviewPending + priReviewPending + grnSupervisePending + grnPendingInvoice + piSupervisePending + piRemarkPending),
      if (_hasItems(salesItems))
        _navMenu(context, 'Sales', Icons.receipt_long_outlined, location,
          ['/customers', '/erp/quotation', '/erp/sales', '/erp/pdf-import', '/erp/field-orders', '/erp/retailer-orders', '/erp/fulfillment', '/erp/delivery-orders', '/erp/sales-invoices', '/erp/schemes', '/erp/npl',
           '/erp/field-returns', '/erp/sales-returns', '/erp/sales-return-invoices', '/erp/sales-report', '/erp/sales-return-report', '/erp/dealer-incentive-report', '/erp/post-incentives', '/erp/incentive-schemes', '/erp/dispatch-summary', '/erp/schemes-report', '/erp/scheme-vouchers-report', '/erp/balance-alert-overrides',
           '/erp/customer-ledger', '/erp/customer-aging', '/erp/customer-balance-report', '/erp/sale-vs-recovery', '/erp/sample-issuance', '/erp/sample-report'],
          _trimDividers(salesItems), badge: soReviewPending + sampleOverdue + fieldOrdersPending + fieldReturnsPending + retailerOrdersPending + shopNewOrders + siReviewPending + customerSupervisePending + doRemarkPending + doSupervisePending + siSupervisePending + sriSupervisePending + siRemarkPending),
      if (_hasItems(posItems))
        _navMenu(context, 'POS', Icons.storefront_outlined, location,
          ['/erp/pos', '/erp/pos-catalog', '/erp/pos-config', '/erp/pos-customer-history', '/erp/pos-held-bills', '/erp/pos-expense-management', '/erp/promoters', '/erp/promoter-ledger'], _trimDividers(posItems)),
      if (_hasItems(reportItems))
        _navMenu(context, 'Reports', Icons.summarize_outlined, location,
          ['/reports/collections', '/reports/margin', '/reports/skipped-receipts', '/reports/receipt-books', '/reports/center'],
          reportItems, badge: receiptSlipPending),
      if (_hasItems(manufacturingItems))
        _navMenu(context, 'Manufacturing', Icons.precision_manufacturing_outlined, location,
          ['/manufacturing/production-floor', '/manufacturing/production-plan', '/manufacturing/product-assembly', '/manufacturing/quick-costing', '/manufacturing/production-voucher', '/manufacturing/job-card', '/manufacturing/qc-checkpoints', '/manufacturing/qc-station', '/manufacturing/job-kiosk', '/manufacturing/duty-roster', '/manufacturing/label-printing',
           '/manufacturing/production-inverse-voucher', '/manufacturing/damage-stock-voucher',
           '/manufacturing/claim-processing-voucher', '/manufacturing/production-report', '/manufacturing/production-waste-report', '/manufacturing/overheads-summary', '/erp/fg-without-bom'],
          _trimDividers(manufacturingItems), badge: jobAckPending + bomSupervisePending + claimSupervisePending + damagePending),
      if (_hasItems(financialItems))
        _navMenu(context, 'Financials', Icons.account_balance_outlined, location,
          ['/erp/chart-of-accounts', '/erp/payment-vouchers', '/erp/receipt-vouchers', '/erp/pdc-voucher', '/financials/payment-advice', '/financials/investors', '/financials/duplicate-references', '/financials/cash-book'],
          _trimDividers(financialItems), badge: paPending + jvPending + dupRefPending + crApprovalPending),
      if (_hasItems(hrItems))
        _navMenu(context, 'HR', Icons.badge_outlined, location,
          ['/hr/employees', '/hr/setup', '/hr/attendance', '/hr/attendance-review', '/hr/attendance-kiosk', '/hr/attendance-board', '/hr/closing-reports', '/hr/leave', '/hr/payroll'], _trimDividers(hrItems), badge: attReviewPending + leavePending + empPending),
      // Logistics — Deliveries (incl. supplier pickups) + Dispatch Orders.
      // Permission-scoped via the registry, so any user granted either item
      // sees this menu — not only admin-tier or the dispatch-manager role.
      if (modules.contains('logistics') && (show('/deliveries') || show('/dispatch-orders') || show('/dispatch-dashboard') || show('/fleet') || show('/logistics-reports')))
        _navMenu(context, 'Logistics', Icons.local_shipping_outlined, location,
          ['/deliveries', '/dispatch-orders', '/dispatch-dashboard', '/fleet', '/logistics-reports'],
          badge: show('/fleet') ? fleetDue : 0,
          [
            if (show('/dispatch-dashboard'))
              _menuItem(context, 'Dispatch Dashboard', Icons.map_outlined, '/dispatch-dashboard', location),
            if (show('/deliveries'))
              _menuItem(context, 'Deliveries', Icons.local_shipping_outlined, '/deliveries', location),
            if (show('/dispatch-orders'))
              _menuItem(context, 'Dispatch Orders', Icons.assignment_outlined, '/dispatch-orders', location),
            if (show('/fleet'))
              _menuItem(context, 'Fleet', Icons.directions_car_outlined, '/fleet', location, badge: fleetDue),
            if (show('/logistics-reports'))
              _menuItem(context, 'Logistics Reports', Icons.summarize_outlined, '/logistics-reports', location),
          ]),
      // Management (Assets/Facility) — lives here so ERP users see it too, not
      // just admin-tier. Self-gated by the /assets and /facility grants.
      if (show('/assets') || show('/assets/report') || show('/facility') || show('/licences'))
        _navMenu(context, 'Management', Icons.domain_outlined, location,
          ['/assets', '/assets/report', '/facility', '/licences'],
          [
            if (show('/assets'))
              _menuItem(context, 'Assets', Icons.chair_outlined, '/assets', location, badge: assetsDue + assetSupervisePending),
            if (show('/assets/report'))
              _menuItem(context, 'Asset Report', Icons.summarize_outlined, '/assets/report', location),
            if (show('/facility'))
              _menuItem(context, 'Facility', Icons.cleaning_services_outlined, '/facility', location, badge: facilityDue),
            if (show('/licences'))
              _menuItem(context, 'Licences & Compliance', Icons.verified_outlined, '/licences', location, badge: compDue),
          ],
          badge: assetsDue + assetSupervisePending + facilityDue + compDue,
        ),
      _navMenu(context, 'ERP', Icons.manage_accounts_outlined, location,
        ['/erp/onboarding', '/erp/branches', '/erp/files', '/erp/automation', '/billing', '/erp/super-summary', '/erp/users', '/erp/admin-settings', '/erp/ai-connector', '/erp/audit-log'],
        [
          _menuItem(context, 'Onboarding Guide', Icons.menu_book_outlined, '/erp/onboarding', location),
          if (show('/erp/branches')) _menuItem(context, 'Branches', Icons.store_outlined, '/erp/branches', location),
          if (show('/erp/files')) _menuItem(context, 'Files', Icons.folder_shared_outlined, '/erp/files', location),
          if (show('/erp/automation')) _menuItem(context, 'Automation', Icons.bolt_outlined, '/erp/automation', location),
          if (user?.role == WebUserRole.masterAdmin || user?.role == WebUserRole.admin)
            _menuItem(context, 'Billing & Subscription', Icons.credit_card_outlined, '/billing', location),
          if (user?.role == WebUserRole.masterAdmin || user?.role == WebUserRole.admin)
            _menuAction(context, 'Request a call back', Icons.support_agent, () => showRequestCallbackDialog(context, ref)),
          if (user?.role == WebUserRole.masterAdmin || user?.role == WebUserRole.admin)
            _menuAction(context, 'Get the Android app', Icons.android, () => openAndroidApp(context)),
          if (_hasItems(erpAdminItems)) _menuLabel('Administration'),
          ..._trimDividers(erpAdminItems),
        ]),
    ];

  // ERP users: Intelligence menu with just the screens granted to them.
  final intelErpItems = <Widget>[
    if (show('/intelligence/dashboard')) _menuItem(context, 'Dashboard', Icons.dashboard_outlined, '/intelligence/dashboard', location),
    if (targetsOn && show('/intelligence/performance')) _menuItem(context, 'Performance', Icons.leaderboard_outlined, '/intelligence/performance', location),
    if (show('/intelligence/placement')) _menuItem(context, 'Placement Audit', Icons.checklist_outlined, '/intelligence/placement', location),
    if (show('/intelligence/score-distribution')) _menuItem(context, 'Score Distribution', Icons.bar_chart_outlined, '/intelligence/score-distribution', location),
    if (show('/intelligence/competitors')) _menuItem(context, 'Competitor Spotting', Icons.flag_outlined, '/intelligence/competitors', location),
    if (show('/intelligence/reports')) _menuItem(context, 'Reports', Icons.assessment_outlined, '/intelligence/reports', location),
    if (show('/products')) _menuItem(context, 'Products', Icons.inventory_2_outlined, '/products', location),
    if (show('/product-lines')) _menuItem(context, 'Product Lines', Icons.layers_outlined, '/product-lines', location),
    if (show('/competitor-categories')) _menuItem(context, 'Competitor Categories', Icons.category_outlined, '/competitor-categories', location),
    if (show('/competitor-brand-aliases')) _menuItem(context, 'Competitor Brand Aliases', Icons.spellcheck_outlined, '/competitor-brand-aliases', location),
  ];

  final opsErpItems = <Widget>[
    if (show('/dashboard')) _menuItem(context, 'Dashboard', Icons.dashboard_outlined, '/dashboard', location),
    if (show('/team')) _menuItem(context, 'Team', Icons.people_outline, '/team', location, badge: devicePending),
    // Same Customers screen as Sales → Customers, same permission.
    if (show('/customers')) _menuItem(context, 'Customers', Icons.store_outlined, '/customers', location, badge: customerSupervisePending),
    if (show('/routes')) _menuItem(context, 'Routes', Icons.route_outlined, '/routes', location),
    if (show('/deliveries')) _menuItem(context, 'Deliveries', Icons.local_shipping_outlined, '/deliveries', location),
    if (show('/operations/route-roster')) _menuItem(context, 'Route Roster', Icons.calendar_view_week_outlined, '/operations/route-roster', location),
    if (show('/live-map')) _menuItem(context, 'Live Map', Icons.map_outlined, '/live-map', location),
    if (show('/operations/retailers')) _menuItem(context, 'Retailers', Icons.storefront_outlined, '/operations/retailers', location),
    if (show('/reports')) _menuItem(context, 'Reports', Icons.bar_chart_outlined, '/reports', location),
    if (show('/reports/combined-summary')) _menuItem(context, 'Combined Trip Summary', Icons.route_outlined, '/reports/combined-summary', location),
    if (show('/reimbursements')) _menuItem(context, 'Reimbursement Approvals', Icons.receipt_long_outlined, '/reimbursements', location, badge: reimbTodo),
    if (show('/compliance')) _menuItem(context, 'Compliance', Icons.rule, '/compliance', location),
    if (show('/operations/time-in-market')) _menuItem(context, 'Time in Market', Icons.timelapse_outlined, '/operations/time-in-market', location),
    if (show('/operations/files')) _menuItem(context, 'Files', Icons.folder_shared_outlined, '/operations/files', location),
    if (show('/operations/notifications')) _menuItem(context, 'Notifications', Icons.campaign_outlined, '/operations/notifications', location),
    if (show('/operations/app-versions')) _menuItem(context, 'App Versions', Icons.system_update_outlined, '/operations/app-versions', location),
  ];

  return <Widget>[
        if (user?.role == WebUserRole.superAdmin) ...[
          _navButton(context, 'Organizations', Icons.business, '/orgs', location),
          _navButton(context, 'Subscriptions', Icons.workspace_premium_outlined, '/subscriptions', location),
          _navButton(context, 'Enquiries', Icons.support_agent_outlined, '/enquiries', location),
          _navButton(context, 'Lead Generation', Icons.travel_explore_outlined, '/leads', location),
          _navButton(context, 'Account Linking', Icons.hub_outlined, '/account-linking', location),
        ],

        if (isDispatch) ...[
          _navButton(context, 'Dispatch Dashboard', Icons.map_outlined, '/dispatch-dashboard', location),
          _navButton(context, 'Deliveries', Icons.local_shipping_outlined, '/deliveries', location),
          _navButton(context, 'Dispatch Orders', Icons.assignment_outlined, '/dispatch-orders', location),
          _navButton(context, 'Fleet', Icons.directions_car_outlined, '/fleet', location),
          _navButton(context, 'Logistics Reports', Icons.summarize_outlined, '/logistics-reports', location),
        ],

        if (isAccountant)
          _navButton(context, 'Orders', Icons.receipt_long, '/orders', location),

        if (isAdminTier) ...[
          if (modules.contains('operations'))
          _navMenu(context, 'Operations', Icons.local_shipping_outlined, location,
            ['/dashboard', '/team', '/customers', '/routes', '/operations/route-roster', '/deliveries', '/live-map', '/reports', '/reports/combined-summary', '/reimbursements', '/compliance', '/operations/time-in-market', '/operations/files', '/operations/notifications', '/operations/retailers', '/settings', '/operations/app-versions'],
            [
              _menuItem(context, 'Dashboard', Icons.dashboard_outlined, '/dashboard', location),
              _menuItem(context, 'Team', Icons.people_outline, '/team', location, badge: devicePending),
              _menuItem(context, 'Customers', Icons.store_outlined, '/customers', location, badge: customerSupervisePending),
              _menuItem(context, 'Routes', Icons.route_outlined, '/routes', location),
              if (show('/operations/route-roster')) _menuItem(context, 'Route Roster', Icons.calendar_view_week_outlined, '/operations/route-roster', location),
              _menuItem(context, 'Deliveries', Icons.local_shipping_outlined, '/deliveries', location),
              _menuItem(context, 'Live Map', Icons.map_outlined, '/live-map', location),
              _menuItem(context, 'Retailers', Icons.storefront_outlined, '/operations/retailers', location),
              _menuLabel('Reports'),
              _menuItem(context, 'Reports', Icons.bar_chart_outlined, '/reports', location),
              _menuItem(context, 'Combined Trip Summary', Icons.route_outlined, '/reports/combined-summary', location),
              _menuItem(context, 'Reimbursement Approvals', Icons.receipt_long_outlined, '/reimbursements', location, badge: reimbTodo),
              _menuItem(context, 'Compliance', Icons.rule, '/compliance', location),
              _menuItem(context, 'Time in Market', Icons.timelapse_outlined, '/operations/time-in-market', location),
              _menuLabel('Setup'),
              _menuItem(context, 'Files', Icons.folder_shared_outlined, '/operations/files', location),
              _menuItem(context, 'Notifications', Icons.campaign_outlined, '/operations/notifications', location),
              if (user?.role == WebUserRole.masterAdmin)
                _menuItem(context, 'App Settings', Icons.settings_outlined, '/settings', location),
              _menuItem(context, 'App Versions', Icons.system_update_outlined, '/operations/app-versions', location),
            ],
            badge: customerSupervisePending + devicePending + reimbTodo,
          ),
          _navMenu(context, 'CRM', Icons.contacts_outlined, location,
            ['/crm/customers', '/crm/follow-ups', '/crm/pipeline', '/crm/supplier-profile'],
            [
              _menuItem(context, 'Customers', Icons.store_outlined, '/crm/customers', location),
              _menuItem(context, 'Pipeline', Icons.view_kanban_outlined, '/crm/pipeline', location),
              _menuItem(context, 'Follow-ups', Icons.task_alt_outlined, '/crm/follow-ups', location, badge: crmOverdue),
              if (show('/crm/supplier-profile')) _menuItem(context, 'Suppliers', Icons.local_shipping_outlined, '/crm/supplier-profile', location, badge: supplierPending),
            ],
            badge: crmOverdue + supplierPending,
          ),
          if (modules.contains('intelligence'))
          _navMenu(context, 'Intelligence', Icons.insights_outlined, location,
            ['/intelligence/dashboard', '/products', '/product-lines', '/competitor-categories', '/competitor-brand-aliases', '/intelligence/placement', '/intelligence/score-distribution', '/intelligence/competitors', '/intelligence/reports',
             if (targetsOn) '/intelligence/performance'],
            [
              _menuItem(context, 'Dashboard', Icons.dashboard_outlined, '/intelligence/dashboard', location),
              if (targetsOn)
                _menuItem(context, 'Performance', Icons.leaderboard_outlined, '/intelligence/performance', location),
              _menuLabel('Field Data'),
              _menuItem(context, 'Placement Audit', Icons.checklist_outlined, '/intelligence/placement', location),
              _menuItem(context, 'Score Distribution', Icons.bar_chart_outlined, '/intelligence/score-distribution', location),
              _menuItem(context, 'Competitor Spotting', Icons.flag_outlined, '/intelligence/competitors', location),
              _menuItem(context, 'Reports', Icons.assessment_outlined, '/intelligence/reports', location),
              _menuLabel('Setup'),
              _menuItem(context, 'Products', Icons.inventory_2_outlined, '/products', location),
              _menuItem(context, 'Product Lines', Icons.layers_outlined, '/product-lines', location),
              _menuItem(context, 'Competitor Categories', Icons.category_outlined, '/competitor-categories', location),
              _menuItem(context, 'Competitor Brand Aliases', Icons.spellcheck_outlined, '/competitor-brand-aliases', location),
            ],
          ),
          ...splitErpMenus(),
        ],

        if (isErpUser && intelErpItems.isNotEmpty && modules.contains('intelligence'))
          _navMenu(context, 'Intelligence', Icons.insights_outlined, location,
            const ['/intelligence/dashboard', '/intelligence/performance', '/intelligence/placement', '/intelligence/score-distribution', '/intelligence/competitors', '/intelligence/reports',
             '/products', '/product-lines', '/competitor-categories', '/competitor-brand-aliases'],
            intelErpItems),

        // ERP users get an Operations menu with just the screens granted to them.
        if (isErpUser && opsErpItems.isNotEmpty && modules.contains('operations'))
          _navMenu(context, 'Operations', Icons.local_shipping_outlined, location,
            const ['/dashboard', '/team', '/customers', '/routes', '/deliveries', '/operations/route-roster', '/live-map', '/operations/retailers',
             '/reports', '/reports/combined-summary', '/reimbursements', '/compliance', '/operations/time-in-market', '/operations/files', '/operations/notifications',
             '/operations/app-versions'],
            opsErpItems,
            badge: devicePending + reimbTodo),

        // Assets/Facility grants live outside erpMenuItems (their menu is built
        // inline from show()), so count them in the gate too.
        if (isErpUser &&
            (erpMenuItems.isNotEmpty || show('/assets') || show('/assets/report') || show('/facility') || show('/licences')))
          ...splitErpMenus(),
  ];
}

// ─── Shared chrome (logo/search/branch/user reused by both layouts) ───────

Widget _searchButton(BuildContext context, WebUser? user, bool Function(String) show) {
  return         IconButton(
          tooltip: 'Search products, customers, suppliers, vouchers, entries  (Ctrl/Cmd + F)',
          icon: Icon(Icons.search, color: AppTheme.menuIconDim, size: 20),
          onPressed: () {
            final oid = user?.orgId;
            if (oid != null) showGlobalSearch(context, orgId: oid, can: show);
          },
        );
}

Widget _branchSelector(WidgetRef ref, Set<String> modules) {
  return         Builder(builder: (ctx) {
          final hasErp = modules.any((m) => ['inventory', 'purchase', 'sales', 'pos'].contains(m));
          if (!hasErp) return const SizedBox.shrink();
          final branches = ref.watch(userBranchesProvider).valueOrNull ?? [];
          final selected = ref.watch(selectedBranchProvider);
          if (branches.isEmpty) return const SizedBox.shrink();
          final role = ref.watch(currentUserProvider)?.role;
          final canAddBranch = role == WebUserRole.admin ||
              role == WebUserRole.masterAdmin ||
              role == WebUserRole.superAdmin;

          // The selected branch must belong to the CURRENT org. Previously this
          // only restored when nothing was selected, so switching org left the
          // old org's branch sitting in the provider: screens kept reporting
          // "Branch: <other org's branch>", and the dropdown rendered blank
          // because its value was not among the items. Worse, that stale id was
          // being passed into queries. So re-validate on every build.
          final selectedId = selected?['id'] as String?;
          final stillValid = selectedId != null && branches.any((b) => b['id'] == selectedId);
          if (!stillValid) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              final cur = ref.read(selectedBranchProvider)?['id'] as String?;
              if (cur != null && branches.any((b) => b['id'] == cur)) return;
              final savedId = html.window.localStorage['op_selected_branch_id'];
              Map<String, dynamic>? restored;
              if (savedId != null) {
                for (final b in branches) {
                  if (b['id'] == savedId) { restored = Map<String, dynamic>.from(b); break; }
                }
              }
              final next = restored ?? Map<String, dynamic>.from(branches.first);
              ref.read(selectedBranchProvider.notifier).state = next;
              html.window.localStorage['op_selected_branch_id'] = next['id'] as String;
            });
          }
          return Container(
            margin: const EdgeInsets.only(right: 8),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
            decoration: BoxDecoration(
              color: AppTheme.menuInk.withOpacity(0.08),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: AppTheme.menuLine),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                // Guard: an id not present in items makes the dropdown render
                // empty. During the frame after an org switch, that is exactly
                // what the stale value was.
                value: stillValid ? selectedId : null,
                dropdownColor: AppTheme.sidebarPanel,
                icon: Icon(Icons.keyboard_arrow_down, color: AppTheme.menuIconFaint, size: 14),
                isDense: true,
                items: [
                  ...branches.map((b) => DropdownMenuItem<String>(
                    value: b['id'] as String,
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Icon(Icons.store_outlined, color: AppTheme.menuIconDim, size: 13),
                      const SizedBox(width: 6),
                      Text(b['name'] as String, style: TextStyle(color: AppTheme.menuInk, fontSize: 12)),
                    ]),
                  )),
                  // Admins only: jump straight to adding a branch.
                  if (canAddBranch)
                    const DropdownMenuItem<String>(
                      value: '__add_branch__',
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.add_circle_outline, color: Color(0xFF93C5FD), size: 14),
                        SizedBox(width: 6),
                        Text('Add new branch', style: TextStyle(color: Color(0xFF93C5FD), fontSize: 12, fontWeight: FontWeight.w600)),
                      ]),
                    ),
                ],
                onChanged: (id) {
                  if (id == null) return;
                  if (id == '__add_branch__') {
                    if (canAddBranch) GoRouter.of(ctx).go('/erp/branches?add=1');
                    return;
                  }
                  final branch = branches.firstWhere((b) => b['id'] == id);
                  ref.read(selectedBranchProvider.notifier).state = branch;
                  html.window.localStorage['op_selected_branch_id'] = id;
                  // If the screen we're on isn't granted at the new branch,
                  // bounce to home rather than leaving a forbidden screen up.
                  final access = ref.read(accessSyncProvider);
                  if (access != null && !access.isAdmin) {
                    try {
                      final loc = GoRouterState.of(ctx).uri.path;
                      if (!access.canAccessRouteAt(loc, id)) {
                        GoRouter.of(ctx).go('/erp/home');
                      }
                    } catch (_) {}
                  }
                  ScaffoldMessenger.of(ctx)
                    ..clearSnackBars()
                    ..showSnackBar(SnackBar(
                      content: Row(mainAxisSize: MainAxisSize.min, children: [
                        const Icon(Icons.check_circle, color: Colors.white, size: 18),
                        const SizedBox(width: 10),
                        Text('Switched to ${branch['name']}'),
                      ]),
                      duration: const Duration(milliseconds: 1500),
                      behavior: SnackBarBehavior.floating,
                      width: 280,
                      backgroundColor: AppTheme.success,
                    ));
                },
              ),
            ),
          );
        });
}

Widget _userMenu(BuildContext context, WidgetRef ref, WebUser? user, Offset offset) {
  return         PopupMenuButton<String>(
          offset: offset,
          color: AppTheme.sidebarPanel,
          elevation: 8,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8),
            side: BorderSide(color: AppTheme.menuLine),
          ),
          onSelected: (v) {
            if (v == 'logout') ref.read(authControllerProvider.notifier).signOut();
            if (v == 'tour') ref.read(tourReplayProvider.notifier).state++;
            if (v == 'menu_style') _pickMenuStyle(context, ref);
            if (v == 'menu_colors') _pickMenuColors(context, ref);
            if (v == 'change_password' && user != null) showSelfPasswordChangeDialog(context, user);
            if (v == 'my_pin' && user != null) showMyPinDialog(context, user);
            if (v == 'sos_trigger') _sosTrigger(context, ref);
            if (v == 'sos_cancel') _sosCancel(context, ref);
            if (v == 'sos_toggle') _sosToggleFeature(context, ref);
          },
          itemBuilder: (_) => [
            PopupMenuItem(
              enabled: false,
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(user?.name ?? '', style: TextStyle(color: AppTheme.menuInk, fontWeight: FontWeight.w600, fontSize: 13)),
                Text(user?.role.name ?? '', style: TextStyle(color: AppTheme.sidebarText, fontSize: 11)),
              ]),
            ),
            const PopupMenuDivider(),
            PopupMenuItem(
              enabled: false,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
              child: const NotificationsMenuTile(),
            ),
            const PopupMenuDivider(),
            PopupMenuItem(
              value: 'change_password',
              child: Row(children: [
                Icon(Icons.lock_reset, size: 15, color: AppTheme.menuIcon),
                SizedBox(width: 8),
                Text('Change password', style: TextStyle(color: AppTheme.menuDim, fontSize: 13)),
              ]),
            ),
            if (canHavePin(user))
              PopupMenuItem(
                value: 'my_pin',
                child: Row(children: [
                  Icon(Icons.pin_outlined, size: 15, color: AppTheme.menuIcon),
                  SizedBox(width: 8),
                  Text('My PIN', style: TextStyle(color: AppTheme.menuDim, fontSize: 13)),
                ]),
              ),
            ..._sosMenuItems(ref, user),
            PopupMenuItem(
              value: 'menu_colors',
              child: Row(children: [
                Icon(Icons.palette_outlined, size: 15, color: AppTheme.menuIcon),
                const SizedBox(width: 8),
                Text('Menu colours', style: TextStyle(color: AppTheme.menuDim, fontSize: 13)),
              ]),
            ),
            PopupMenuItem(
              value: 'menu_style',
              child: Row(children: [
                Icon(Icons.dashboard_customize_outlined, size: 15, color: AppTheme.menuIcon),
                SizedBox(width: 8),
                Text('Menu style', style: TextStyle(color: AppTheme.menuDim, fontSize: 13)),
              ]),
            ),
            PopupMenuItem(
              value: 'tour',
              child: Row(children: [
                Icon(Icons.tour_outlined, size: 15, color: AppTheme.menuIcon),
                SizedBox(width: 8),
                Text('Replay welcome tour', style: TextStyle(color: AppTheme.menuDim, fontSize: 13)),
              ]),
            ),
            PopupMenuItem(
              value: 'logout',
              child: Row(children: [
                Icon(Icons.logout, size: 15, color: AppTheme.menuIcon),
                SizedBox(width: 8),
                Text('Sign out', style: TextStyle(color: AppTheme.menuDim, fontSize: 13)),
              ]),
            ),
            if (webVersionLabel.isNotEmpty) ...[
              const PopupMenuDivider(),
              PopupMenuItem(
                enabled: false,
                height: 28,
                child: Text(webVersionLabel, style: TextStyle(color: AppTheme.sidebarText, fontSize: 10.5)),
              ),
            ],
          ],
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Row(children: [
              CircleAvatar(
                radius: 13,
                backgroundColor: AppTheme.primary,
                child: Text(
                  user?.name.substring(0, 1).toUpperCase() ?? 'U',
                  style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w700),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                user?.name.split(' ').first ?? '',
                style: TextStyle(color: AppTheme.menuDim, fontSize: 13),
              ),
              const SizedBox(width: 4),
              Icon(Icons.keyboard_arrow_down, color: AppTheme.menuIconFaint, size: 14),
            ]),
          ),
        );
}

// ─── SOS kill switch (in the user dropdown) ─────────────────────────────────
// A master-admin availability toggle (org_sos.enabled). When enabled, ANY
// logged-in user can trigger a lockdown that logs everyone out and blocks login
// until a master admin cancels it.
List<PopupMenuEntry<String>> _sosMenuItems(WidgetRef ref, WebUser? user) {
  final sos = ref.read(orgSosProvider).valueOrNull;
  final active = sos?['active'] == true;
  final enabled = sos?['enabled'] == true;
  final isMaster = user?.role == WebUserRole.masterAdmin || user?.role == WebUserRole.superAdmin;
  final items = <PopupMenuEntry<String>>[];
  // Nothing to show unless the feature is on, or you're a master admin (who can
  // turn it on) or a lockdown is currently active.
  if (!enabled && !isMaster && !active) return items;
  items.add(const PopupMenuDivider());
  if (active && isMaster) {
    items.add(const PopupMenuItem(
      value: 'sos_cancel',
      child: Row(children: [
        Icon(Icons.lock_open, size: 15, color: Color(0xFF34D399)),
        SizedBox(width: 8),
        Text('Cancel SOS lockdown', style: TextStyle(color: Color(0xFF34D399), fontSize: 13, fontWeight: FontWeight.w700)),
      ]),
    ));
  }
  if (enabled && !active) {
    items.add(const PopupMenuItem(
      value: 'sos_trigger',
      child: Row(children: [
        Icon(Icons.sos, size: 16, color: Color(0xFFF87171)),
        SizedBox(width: 8),
        Text('Trigger SOS lockdown', style: TextStyle(color: Color(0xFFF87171), fontSize: 13, fontWeight: FontWeight.w700)),
      ]),
    ));
  }
  if (isMaster) {
    items.add(PopupMenuItem(
      value: 'sos_toggle',
      child: Row(children: [
        Icon(enabled ? Icons.toggle_on : Icons.toggle_off, size: 17, color: AppTheme.menuIcon),
        const SizedBox(width: 8),
        Text(enabled ? 'Disable SOS kill switch' : 'Enable SOS kill switch',
            style: TextStyle(color: AppTheme.menuDim, fontSize: 13)),
      ]),
    ));
  }
  return items;
}

Future<void> _writeSos(WidgetRef ref, {bool? active, bool? enabled}) async {
  final user = ref.read(currentUserProvider);
  final orgId = user?.orgId;
  if (orgId == null) return;
  final now = DateTime.now().toUtc().toIso8601String();
  final payload = <String, dynamic>{'org_id': orgId, 'updated_at': now};
  if (active != null) {
    payload['active'] = active;
    if (active) {
      payload['triggered_by'] = user?.id;
      payload['triggered_by_name'] = user?.name;
      payload['triggered_at'] = now;
    } else {
      payload['cancelled_by'] = user?.id;
      payload['cancelled_at'] = now;
    }
  }
  if (enabled != null) payload['enabled'] = enabled;
  await Supabase.instance.client.from('org_sos').upsert(payload, onConflict: 'org_id');
}

Future<void> _sosTrigger(BuildContext context, WidgetRef ref) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Row(children: [
        Icon(Icons.sos, color: AppTheme.danger), SizedBox(width: 8), Text('Trigger SOS lockdown?'),
      ]),
      content: const Text(
          'This immediately signs out EVERY user in your organization and blocks '
          'all logins — only the master admin can sign in. It stays locked until '
          'a master admin cancels it. Use only in an emergency.'),
      actions: [
        TextButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(false), child: const Text('Cancel')),
        ElevatedButton(
          style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger, foregroundColor: Colors.white),
          onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(true),
          child: const Text('Lock down now'),
        ),
      ],
    ),
  );
  if (ok != true) return;
  try {
    await _writeSos(ref, active: true);
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not trigger SOS: $e')));
    }
  }
}

Future<void> _sosCancel(BuildContext context, WidgetRef ref) async {
  try {
    await _writeSos(ref, active: false);
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('SOS lockdown cancelled — users can sign in again.')));
    }
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not cancel SOS: $e')));
    }
  }
}

Future<void> _sosToggleFeature(BuildContext context, WidgetRef ref) async {
  final current = ref.read(orgSosProvider).valueOrNull?['enabled'] == true;
  try {
    await _writeSos(ref, enabled: !current);
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(current ? 'SOS kill switch disabled.' : 'SOS kill switch enabled.')));
    }
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not update: $e')));
    }
  }
}

// ─── Top Navigation Bar ────────────────────────────────────────

/// Organization switcher — shown in place of the static org name. Static text
/// when the login belongs to a single org; a dropdown (distinct from the branch
/// selector: apartment icon + unfold arrows, at the top, not the branch toggle)
/// when it belongs to several. Switching re-hydrates the session and reloads so
/// every screen re-queries under the new org.
class _OrgSwitcher extends ConsumerWidget {
  const _OrgSwitcher();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = ref.watch(currentUserProvider);
    final orgName = user?.orgName ?? '';
    if (orgName.isEmpty) return const SizedBox.shrink();
    final mems = ref.watch(orgMembershipsProvider).valueOrNull ?? const [];
    final multi = mems.length > 1;

    Widget label(bool showArrows) => Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.apartment_rounded, size: 15, color: AppTheme.menuIconFaint),
          const SizedBox(width: 6),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 200),
            child: Text(orgName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    color: AppTheme.menuInk, fontWeight: FontWeight.w600, fontSize: 13)),
          ),
          if (showArrows)
            Padding(
              padding: EdgeInsets.only(left: 4),
              child: Icon(Icons.unfold_more_rounded, size: 16, color: AppTheme.menuIconDim),
            ),
        ]);

    const kJoin = '__join_org__';

    Future<void> doSwitch(String orgId) async {
      if (orgId == user?.orgId) return;
      String targetName = 'organization';
      for (final m in mems) {
        if (m['org_id'] == orgId) {
          targetName = (m['org_name'] as String?) ?? targetName;
        }
      }
      try {
        // Show the "Organization switched" animation, run the switch, then do a
        // full reload — the simplest, safest way to guarantee every screen
        // re-queries under the new org (current_user_org_id now returns it).
        showOrgSwitchedAnimation(context, targetName);
        await ref.read(authControllerProvider.notifier).switchOrg(orgId);
        await Future<void>.delayed(const Duration(milliseconds: 1050));
        html.window.location.reload();
      } catch (e) {
        if (context.mounted) {
          Navigator.of(context, rootNavigator: true).maybePop();
          ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Could not switch organization: $e')));
        }
      }
    }

    return PopupMenuButton<String>(
      tooltip: multi ? 'Switch organization' : 'Organizations',
      offset: const Offset(0, 34),
      onSelected: (value) async {
        if (value == kJoin) {
          await showJoinOrgDialog(context);
          return;
        }
        await doSwitch(value);
      },
      itemBuilder: (_) => [
        if (multi) ...[
          const PopupMenuItem<String>(
            enabled: false,
            height: 28,
            child: Text('SWITCH ORGANIZATION',
                style: TextStyle(
                    fontSize: 10, fontWeight: FontWeight.w800, color: Colors.black45)),
          ),
          for (final m in mems)
            PopupMenuItem<String>(
              value: m['org_id'] as String,
              child: Row(children: [
                Icon(
                    m['org_id'] == user?.orgId
                        ? Icons.check_circle
                        : Icons.apartment_outlined,
                    size: 16,
                    color: m['org_id'] == user?.orgId
                        ? const Color(0xFF2F6FED)
                        : Colors.black45),
                const SizedBox(width: 8),
                Expanded(
                    child: Text((m['org_name'] as String?) ?? '',
                        style: const TextStyle(fontSize: 13))),
                const SizedBox(width: 8),
                Text((m['role'] as String?) ?? '',
                    style: const TextStyle(fontSize: 10, color: Colors.black45)),
              ]),
            ),
          const PopupMenuDivider(),
        ],
        PopupMenuItem<String>(
          value: kJoin,
          child: Row(children: const [
            Icon(Icons.add_business_outlined, size: 16, color: Color(0xFF2F6FED)),
            SizedBox(width: 8),
            Text('Join an organization…',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          ]),
        ),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          border: Border.all(color: AppTheme.menuLine),
          borderRadius: BorderRadius.circular(6),
        ),
        child: label(true),
      ),
    );
  }
}

/// Dialog to redeem an org join code (OTP) from the org switcher. On success it
/// plays the switch animation and reloads so the newly-joined org appears.
Future<void> showJoinOrgDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (_) => const _JoinOrgDialog(),
  );
}

class _JoinOrgDialog extends StatefulWidget {
  const _JoinOrgDialog();
  @override
  State<_JoinOrgDialog> createState() => _JoinOrgDialogState();
}

class _JoinOrgDialogState extends State<_JoinOrgDialog> {
  final _ctrl = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final code = _ctrl.text.trim();
    if (code.isEmpty) {
      setState(() => _error = 'Enter the code your admin gave you.');
      return;
    }
    setState(() { _busy = true; _error = null; });
    try {
      final res = await Supabase.instance.client
          .rpc('redeem_org_join_code', params: {'p_code': code});
      final orgName = (res as String?) ?? 'the organization';
      if (!mounted) return;
      Navigator.of(context).pop();
      showOrgSwitchedAnimation(context, orgName);
      await Future<void>.delayed(const Duration(milliseconds: 1050));
      html.window.location.reload();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.toString().replaceFirst('Exception: ', '').split('\n').first;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Join an organization'),
      content: SizedBox(
        width: 360,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Align(
            alignment: Alignment.centerLeft,
            child: Text(
              'Enter the join code shown by the organization’s admin. You’ll be added as an admin and can switch to it from here.',
              style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary),
            ),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _ctrl,
            autofocus: true,
            enabled: !_busy,
            textAlign: TextAlign.center,
            style: const TextStyle(
                fontSize: 24, fontWeight: FontWeight.w800, letterSpacing: 6),
            keyboardType: TextInputType.number,
            decoration: InputDecoration(
              hintText: '000000',
              counterText: '',
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
            ),
            maxLength: 6,
            onSubmitted: (_) => _busy ? null : _submit(),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: Text(_error!,
                  style: const TextStyle(color: AppTheme.danger, fontSize: 12.5)),
            ),
          ],
        ]),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          onPressed: _busy ? null : _submit,
          style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary),
          child: _busy
              ? const SizedBox(
                  height: 16, width: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
              : const Text('Join'),
        ),
      ],
    );
  }
}

class _TopNav extends ConsumerWidget {
  final WebUser? user;
  const _TopNav({this.user});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final location = GoRouterState.of(context).matchedLocation;
    final modules = ref.watch(orgModulesProvider).valueOrNull ?? {};
    final navItems = _buildNavItems(context, ref, user, location);
    final show = _showFn(ref, user);

    return Container(
      height: 52,
      decoration: BoxDecoration(
        color: AppTheme.sidebar,
        border: Border(bottom: BorderSide(color: AppTheme.menuLine)),
      ),
      child: Row(children: [
        // ── Logo ────────────────────────────────────────────────────────────
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Tooltip(
            message: 'Go to Dashboard',
            child: InkWell(
              onTap: () => GoRouter.of(context).go('/dashboard'),
              borderRadius: BorderRadius.circular(6),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                child: Row(children: [
                  const BrandLogo(size: 28),
                  const SizedBox(width: 8),
                  Text('Opstation', style: TextStyle(color: AppTheme.menuInk, fontWeight: FontWeight.w700, fontSize: 14)),
                ]),
              ),
            ),
          ),
        ),
        if ((user?.orgName ?? '').isNotEmpty) ...[
          Container(width: 1, height: 28, color: AppTheme.menuLine),
          const SizedBox(width: 10),
          const _OrgSwitcher(),
          const SizedBox(width: 6),
        ],
        Container(width: 1, height: 28, color: AppTheme.menuLine),
        const SizedBox(width: 4),
        Expanded(child: _NavStrip(children: navItems)),
        _searchButton(context, user, show),
        _navLayoutToggle(ref, NavLayout.top),
        const SizedBox(width: 4),
        _branchSelector(ref, modules),
        Container(width: 1, height: 28, color: AppTheme.menuLine),
        const WebAttendanceButton(), const NotificationBell(), _userMenu(context, ref, user, const Offset(0, 52)),
      ]),
    );
  }
}

/// The top bar's menu row. When the menus are wider than the screen, ‹ ›
/// arrows appear at the ends (each hides at its end), and the mouse wheel or
/// a trackpad swipe over the row slides it sideways. Also stops the browser
/// from turning a sideways trackpad swipe into Back / Forward.
class _NavStrip extends StatefulWidget {
  final List<Widget> children;
  const _NavStrip({required this.children});
  @override
  State<_NavStrip> createState() => _NavStripState();
}

class _NavStripState extends State<_NavStrip> {
  final _ctrl = ScrollController();
  bool _left = false, _right = false;
  static bool _swipeGuardSet = false;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_update);
    WidgetsBinding.instance.addPostFrameCallback((_) => _update());
    if (!_swipeGuardSet) {
      _swipeGuardSet = true;
      try {
        html.document.documentElement?.style.setProperty('overscroll-behavior-x', 'none');
        html.document.body?.style.setProperty('overscroll-behavior-x', 'none');
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _update() {
    if (!mounted || !_ctrl.hasClients) return;
    final p = _ctrl.position;
    final l = p.pixels > 2;
    final r = p.pixels < p.maxScrollExtent - 2;
    if (l != _left || r != _right) setState(() { _left = l; _right = r; });
  }

  void _by(double dx) {
    if (!_ctrl.hasClients) return;
    final p = _ctrl.position;
    final to = (p.pixels + dx).clamp(0.0, p.maxScrollExtent);
    _ctrl.animateTo(to, duration: const Duration(milliseconds: 250), curve: Curves.easeOutCubic);
  }

  Widget _arrow(IconData icon, VoidCallback onTap, bool leftSide) => Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: leftSide ? Alignment.centerLeft : Alignment.centerRight,
            end: leftSide ? Alignment.centerRight : Alignment.centerLeft,
            colors: [AppTheme.sidebar, AppTheme.sidebar.withOpacity(0)],
          ),
        ),
        child: IconButton(
          tooltip: leftSide ? 'More menus' : 'More menus',
          visualDensity: VisualDensity.compact,
          icon: Icon(icon, color: AppTheme.menuInk, size: 20),
          onPressed: onTap,
        ),
      );

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, box) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _update());
      final step = (box.maxWidth * 0.6).clamp(160.0, 600.0);
      return Listener(
        // Mouse wheel / trackpad over the menu row scrolls it sideways.
        onPointerSignal: (e) {
          if (e is PointerScrollEvent && _ctrl.hasClients) {
            final d = e.scrollDelta.dx.abs() > e.scrollDelta.dy.abs() ? e.scrollDelta.dx : e.scrollDelta.dy;
            final p = _ctrl.position;
            _ctrl.jumpTo((p.pixels + d).clamp(0.0, p.maxScrollExtent));
          }
        },
        child: Stack(children: [
          NotificationListener<ScrollMetricsNotification>(
            onNotification: (_) {
              _update();
              return false;
            },
            child: SingleChildScrollView(
              controller: _ctrl,
              scrollDirection: Axis.horizontal,
              child: Row(children: widget.children),
            ),
          ),
          if (_left)
            Positioned(left: 0, top: 0, bottom: 0, child: _arrow(Icons.chevron_left, () => _by(-step), true)),
          if (_right)
            Positioned(right: 0, top: 0, bottom: 0, child: _arrow(Icons.chevron_right, () => _by(step), false)),
        ]),
      );
    });
  }
}

// ─── Side Navigation Bar ──────────────────────────────────────

class _SideNav extends ConsumerWidget {
  final WebUser? user;
  const _SideNav({this.user});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final location = GoRouterState.of(context).matchedLocation;
    final modules = ref.watch(orgModulesProvider).valueOrNull ?? {};
    final navItems = _buildNavItems(context, ref, user, location);
    final show = _showFn(ref, user);

    return Container(
      width: 232,
      decoration: BoxDecoration(
        color: AppTheme.sidebar,
        border: Border(right: BorderSide(color: AppTheme.menuLine)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 14, 8, 10),
          child: Row(children: [
            Expanded(
              child: Tooltip(
                message: 'Go to Dashboard',
                child: InkWell(
                  onTap: () => GoRouter.of(context).go('/dashboard'),
                  borderRadius: BorderRadius.circular(6),
                  child: Row(children: [
                    const BrandLogo(size: 28),
                    const SizedBox(width: 8),
                    Flexible(child: Text('Opstation', maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: AppTheme.menuInk, fontWeight: FontWeight.w700, fontSize: 14))),
                  ]),
                ),
              ),
            ),
            _navLayoutToggle(ref, NavLayout.side),
          ]),
        ),
        if ((user?.orgName ?? '').isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 12, 10),
            child: Row(children: [
              Icon(Icons.apartment_rounded, size: 14, color: AppTheme.menuIconFaint),
              const SizedBox(width: 6),
              Expanded(
                child: Text(user?.orgName ?? '', maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: AppTheme.menuInk, fontWeight: FontWeight.w600, fontSize: 12)),
              ),
            ]),
          ),
        Divider(height: 1, color: AppTheme.menuLine),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: navItems),
          ),
        ),
        Divider(height: 1, color: AppTheme.menuLine),
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
          child: Row(children: [
            _searchButton(context, user, show),
            const Spacer(),
            const WebAttendanceButton(), const NotificationBell(), _userMenu(context, ref, user, const Offset(0, 8)),
          ]),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: Align(alignment: Alignment.centerLeft, child: _branchSelector(ref, modules)),
        ),
      ]),
    );
  }
}


// ─── Nav helpers ──────────────────────────────────────────────────────────────

Widget _navButton(BuildContext context, String label, IconData icon, String path, String location, {int badge = 0}) =>
    _NavBtn(label: label, icon: icon, path: path, location: location, badge: badge);

class _NavBtn extends StatelessWidget {
  final String label, path, location;
  final IconData icon;
  final int badge;
  const _NavBtn({required this.label, required this.icon, required this.path, required this.location, this.badge = 0});

  @override
  Widget build(BuildContext context) {
  final isActive = location == path || location.startsWith('$path/');
  return InkWell(
    onTap: () => GoRouter.of(context).go(path),
    borderRadius: BorderRadius.circular(6),
    hoverColor: AppTheme.menuHover,
    child: Container(
      margin: const EdgeInsets.symmetric(horizontal: 2, vertical: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: isActive
          ? BoxDecoration(color: AppTheme.primary.withOpacity(0.3), borderRadius: BorderRadius.circular(6))
          : null,
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 14, color: isActive ? AppTheme.menuInk : AppTheme.menuIcon),
        const SizedBox(width: 5),
        Text(label, style: TextStyle(
          color: isActive ? AppTheme.menuInk : AppTheme.sidebarText,
          fontSize: 13,
          fontWeight: isActive ? FontWeight.w700 : FontWeight.w500,
        )),
        if (badge > 0) ...[
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
            decoration: BoxDecoration(
              color: AppTheme.danger,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(badge > 99 ? '99+' : '$badge',
                style: const TextStyle(
                    color: Colors.white, fontSize: 9, fontWeight: FontWeight.w700)),
          ),
        ],
      ]),
    ),
  );
  }
}

Widget _navMenu(
  BuildContext context,
  String label,
  IconData icon,
  String location,
  List<String> activePaths,
  List<Widget> items, {
  int badge = 0,
}) {
  // On phones the nav lives in a Drawer, where a hover/click popup is poor UX.
  // Render an inline expand/collapse section instead.
  if (MediaQuery.of(context).size.width < _MainLayoutState.kMobileBreakpoint) {
    return _DrawerNavMenu(
      label: label, icon: icon, location: location,
      activePaths: activePaths, items: items, badge: badge,
    );
  }
  return _HoverNavMenu(
    label: label,
    icon: icon,
    location: location,
    activePaths: activePaths,
    items: items,
    badge: badge,
  );
}

/// Inline expand/collapse nav section used inside the mobile Drawer. Expands by
/// default when one of its routes is active.
class _DrawerNavMenu extends StatefulWidget {
  final String label;
  final IconData icon;
  final String location;
  final List<String> activePaths;
  final List<Widget> items;
  final int badge;
  const _DrawerNavMenu({
    required this.label,
    required this.icon,
    required this.location,
    required this.activePaths,
    required this.items,
    this.badge = 0,
  });
  @override
  State<_DrawerNavMenu> createState() => _DrawerNavMenuState();
}

class _DrawerNavMenuState extends State<_DrawerNavMenu> {
  late bool _open;
  @override
  void initState() {
    super.initState();
    // Start every section collapsed — the drawer opens tidy, and the user taps
    // the section they want. (Previously the section holding the current route
    // auto-expanded, so Operations was always open on the home screen.)
    _open = false;
  }

  @override
  Widget build(BuildContext context) {
    final isActive = widget.activePaths.any((p) => widget.location.startsWith(p));
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      InkWell(
        onTap: () => setState(() => _open = !_open),
        borderRadius: BorderRadius.circular(6),
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
          decoration: isActive
              ? BoxDecoration(color: AppTheme.primary.withOpacity(0.18), borderRadius: BorderRadius.circular(6))
              : null,
          child: Row(children: [
            Icon(widget.icon, size: 16, color: isActive ? AppTheme.menuInk : AppTheme.menuIcon),
            const SizedBox(width: 10),
            Expanded(child: Text(widget.label, style: TextStyle(
              color: isActive ? AppTheme.menuInk : AppTheme.sidebarText,
              fontSize: 14, fontWeight: FontWeight.w600))),
            if (widget.badge > 0) ...[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(color: Colors.red, borderRadius: BorderRadius.circular(8)),
                child: Text('${widget.badge}', style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.w700)),
              ),
              const SizedBox(width: 6),
            ],
            Icon(_open ? Icons.expand_less : Icons.expand_more, size: 18, color: AppTheme.menuIcon),
          ]),
        ),
      ),
      if (_open)
        Padding(
          padding: const EdgeInsets.only(left: 14, bottom: 4),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: widget.items),
        ),
    ]);
  }
}

/// Nav dropdown. In the TOP bar it opens on hover and closes shortly after the
/// pointer leaves both the trigger and the panel (click still toggles it).
/// In the SIDEBAR layout hover does nothing — it opens/closes on click only,
/// and closes on an outside click or when an item is chosen.
class _HoverNavMenu extends ConsumerStatefulWidget {
  final String label;
  final IconData icon;
  final String location;
  final List<String> activePaths;
  final List<Widget> items;
  final int badge;
  const _HoverNavMenu({
    required this.label,
    required this.icon,
    required this.location,
    required this.activePaths,
    required this.items,
    this.badge = 0,
  });
  @override
  ConsumerState<_HoverNavMenu> createState() => _HoverNavMenuState();
}

class _HoverNavMenuState extends ConsumerState<_HoverNavMenu> {
  final MenuController _controller = MenuController();
  Timer? _closeTimer;

  void _openNow() {
    _closeTimer?.cancel();
    if (!_controller.isOpen) _controller.open();
  }

  void _scheduleClose() {
    _closeTimer?.cancel();
    _closeTimer = Timer(const Duration(milliseconds: 180), () {
      if (mounted && _controller.isOpen) _controller.close();
    });
  }

  @override
  void dispose() {
    _closeTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final location = widget.location;
    final isActive = widget.activePaths.any((p) => location.startsWith(p));
    // Sidebar layout: click-to-open only (no hover open / hover close).
    final hover = ref.watch(navLayoutProvider) != NavLayout.side;
    return MenuAnchor(
      controller: _controller,
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(AppTheme.sidebarPanel),
        elevation: const WidgetStatePropertyAll(12),
        shadowColor: WidgetStatePropertyAll(Colors.black54),
        shape: WidgetStatePropertyAll(RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(color: AppTheme.menuLine),
        )),
        padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(vertical: 6)),
      ),
      menuChildren: [
        // Keep the menu open while the pointer is over the panel.
        MouseRegion(
          onEnter: (_) => _closeTimer?.cancel(),
          onExit: (_) { if (hover) _scheduleClose(); },
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: widget.items,
          ),
        ),
      ],
      builder: (ctx, controller, _) {
        return MouseRegion(
          onEnter: (_) { if (hover) _openNow(); },
          onExit: (_) { if (hover) _scheduleClose(); },
          child: InkWell(
            onTap: () => controller.isOpen ? controller.close() : controller.open(),
            borderRadius: BorderRadius.circular(6),
            hoverColor: AppTheme.menuHover,
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 2, vertical: 8),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: isActive
                  ? BoxDecoration(color: AppTheme.primary.withOpacity(0.3), borderRadius: BorderRadius.circular(6))
                  : null,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(widget.icon, size: 14, color: isActive ? AppTheme.menuInk : AppTheme.menuIcon),
                const SizedBox(width: 5),
                Text(widget.label, style: TextStyle(
                  color: isActive ? AppTheme.menuInk : AppTheme.sidebarText,
                  fontSize: 13,
                  fontWeight: isActive ? FontWeight.w700 : FontWeight.w500,
                )),
                if (widget.badge > 0) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                    decoration: BoxDecoration(
                      color: AppTheme.danger,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(widget.badge > 99 ? '99+' : '${widget.badge}',
                        style: TextStyle(
                            color: AppTheme.menuInk,
                            fontSize: 9,
                            fontWeight: FontWeight.w700)),
                  ),
                ],
                const SizedBox(width: 3),
                Icon(
                  controller.isOpen ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down,
                  size: 13,
                  color: isActive ? AppTheme.menuDim : AppTheme.sidebarText,
                ),
              ]),
            ),
          ),
        );
      },
    );
  }
}

void _openInNewTab(BuildContext context, String path, Offset pos) {
  final href = html.window.location.href;
  final hashIdx = href.indexOf('#');
  final origin = hashIdx != -1 ? href.substring(0, hashIdx) : href;
  final url = '$origin#$path';
  showMenu(
    context: context,
    position: RelativeRect.fromLTRB(pos.dx, pos.dy, pos.dx + 1, pos.dy + 1),
    color: AppTheme.menuInk,
    items: [
      PopupMenuItem(
        onTap: () => html.window.open(url, '_blank'),
        child: Row(children: [
          const Icon(Icons.open_in_new, size: 15, color: Colors.grey),
          const SizedBox(width: 10),
          const Text('Open in new tab', style: TextStyle(fontSize: 13)),
        ]),
      ),
    ],
  );
}

// Menu entry that runs an action (opens a dialog / link) instead of navigating.
Widget _menuAction(BuildContext context, String label, IconData icon, VoidCallback onPressed) {
  return MenuItemButton(
    style: ButtonStyle(
      foregroundColor: WidgetStatePropertyAll(AppTheme.menuDim),
      padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 16, vertical: 10)),
      minimumSize: const WidgetStatePropertyAll(Size(220, 38)),
      backgroundColor: WidgetStateProperty.resolveWith((s) =>
          s.contains(WidgetState.hovered) ? AppTheme.menuInk.withOpacity(0.08) : Colors.transparent),
    ),
    leadingIcon: Icon(icon, size: 15, color: AppTheme.menuIconFaint),
    onPressed: onPressed,
    child: Text(label, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w400)),
  );
}

Widget _menuItem(BuildContext context, String label, IconData icon, String path, String location, {int badge = 0, bool emphasize = false}) =>
    _MenuItemW(label: label, icon: icon, path: path, location: location, badge: badge, emphasize: emphasize);

class _MenuItemW extends StatelessWidget {
  final String label, path, location;
  final IconData icon;
  final int badge;
  final bool emphasize;
  final bool selected; // keyboard selection in a searchable panel
  final VoidCallback? onPicked; // e.g. close the pop-up it sits in
  const _MenuItemW({required this.label, required this.icon, required this.path, required this.location, this.badge = 0, this.emphasize = false, this.selected = false, this.onPicked});

  @override
  Widget build(BuildContext context) {
  final isActive = location == path;
  final strong = isActive || emphasize || selected;
  // Taken now: a dropdown runs onPressed after it has closed, when this widget's own context is already gone.
  final router = GoRouter.of(context);
  return GestureDetector(
    onSecondaryTapDown: (d) => _openInNewTab(context, path, d.globalPosition),
    child: MenuItemButton(
      style: ButtonStyle(
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (selected) return AppTheme.primary.withOpacity(0.45);
          if (isActive) return AppTheme.primary.withOpacity(0.2);
          if (states.contains(WidgetState.hovered)) return AppTheme.menuInk.withOpacity(0.08);
          if (emphasize) return AppTheme.menuInk.withOpacity(0.06); // persistent highlight
          return Colors.transparent;
        }),
        foregroundColor: WidgetStatePropertyAll(strong ? Colors.white : AppTheme.menuDim),
        padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 16, vertical: 10)),
        minimumSize: const WidgetStatePropertyAll(Size(220, 38)),
      ),
      leadingIcon: Icon(icon, size: 15, color: strong ? AppTheme.menuInk : AppTheme.menuIconFaint),
      trailingIcon: badge > 0
          ? Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: AppTheme.danger,
                borderRadius: BorderRadius.circular(9),
              ),
              child: Text(badge > 99 ? '99+' : '$badge',
                  style: TextStyle(
                      color: AppTheme.menuInk,
                      fontSize: 10,
                      fontWeight: FontWeight.w700)),
            )
          : null,
      onPressed: () { onPicked?.call(); router.go(path); },
      child: Text(label, style: TextStyle(fontSize: 13, fontWeight: strong ? FontWeight.w700 : FontWeight.w400)),
    ),
  );
  }
}

/// Menu entries (including those inside collapsible groups) whose name — or whose group's name — contains [q].
List<Widget> _filterMenuItems(List<Widget> items, String q) {
  final k = q.toLowerCase().trim();
  final out = <Widget>[];
  void walk(List<Widget> l, bool parentHit) {
    for (final w in l) {
      if (w is _MenuItemW) {
        if (parentHit || w.label.toLowerCase().contains(k)) out.add(w);
      } else if (w is _CollapsibleMenuGroup) {
        walk(w.items, parentHit || w.label.toLowerCase().contains(k));
      }
    }
  }
  walk(items, false);
  return out;
}

Widget _subMenu(
  BuildContext context,
  String label,
  IconData icon,
  String location,
  List<Widget> items,
  List<String> paths,
) {
  final isActive = paths.any((p) => location == p);
  return SubmenuButton(
    style: ButtonStyle(
      backgroundColor: WidgetStateProperty.resolveWith((states) {
        if (isActive) return AppTheme.primary.withOpacity(0.2);
        if (states.contains(WidgetState.hovered)) return AppTheme.menuInk.withOpacity(0.08);
        return Colors.transparent;
      }),
      foregroundColor: WidgetStatePropertyAll(isActive ? Colors.white : AppTheme.menuDim),
      padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 16, vertical: 10)),
      minimumSize: const WidgetStatePropertyAll(Size(220, 38)),
    ),
    menuStyle: MenuStyle(
      backgroundColor: WidgetStatePropertyAll(AppTheme.sidebarPanel),
      elevation: const WidgetStatePropertyAll(12),
      shape: WidgetStatePropertyAll(RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: AppTheme.menuLine),
      )),
    ),
    leadingIcon: Icon(icon, size: 15, color: isActive ? AppTheme.menuInk : AppTheme.menuIconFaint),
    menuChildren: items,
    child: Text(label, style: TextStyle(fontSize: 13, fontWeight: isActive ? FontWeight.w600 : FontWeight.w400)),
  );
}

/// A menu entry that opens and closes its items in place when clicked (no hover fly-out, so it works
/// with a touchpad and never closes while the pointer travels to it).
class _CollapsibleMenuGroup extends StatefulWidget {
  final String label;
  final IconData icon;
  final String location;
  final List<Widget> items;
  final List<String> paths;
  const _CollapsibleMenuGroup({required this.label, required this.icon, required this.location, required this.items, required this.paths});
  @override
  State<_CollapsibleMenuGroup> createState() => _CollapsibleMenuGroupState();
}

class _CollapsibleMenuGroupState extends State<_CollapsibleMenuGroup> {
  late bool _open = widget.paths.contains(widget.location);

  @override
  Widget build(BuildContext context) {
    final active = widget.paths.contains(widget.location);
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      MenuItemButton(
        closeOnActivate: false,
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (active && !_open) return AppTheme.primary.withOpacity(0.2);
            if (states.contains(WidgetState.hovered)) return AppTheme.menuInk.withOpacity(0.08);
            return Colors.transparent;
          }),
          foregroundColor: WidgetStatePropertyAll(active ? Colors.white : AppTheme.menuDim),
          padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 16, vertical: 10)),
          minimumSize: const WidgetStatePropertyAll(Size(220, 38)),
        ),
        leadingIcon: Icon(widget.icon, size: 15, color: active ? AppTheme.menuInk : AppTheme.menuIconFaint),
        trailingIcon: Icon(_open ? Icons.expand_less : Icons.expand_more, size: 18, color: AppTheme.menuIconFaint),
        onPressed: () => setState(() => _open = !_open),
        child: Text(widget.label, style: TextStyle(fontSize: 13, fontWeight: active ? FontWeight.w600 : FontWeight.w400)),
      ),
      if (_open)
        Padding(
          padding: const EdgeInsets.only(left: 14),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: widget.items),
        ),
    ]);
  }
}

bool _hasItems(List<Widget> items) => items.any((w) => w is! Divider);

List<Widget> _trimDividers(List<Widget> items) {
  final out = <Widget>[];
  for (final w in items) {
    if (w is Divider && (out.isEmpty || out.last is Divider)) continue;
    out.add(w);
  }
  while (out.isNotEmpty && out.last is Divider) {
    out.removeLast();
  }
  return out;
}

Widget _menuDivider() => Divider(height: 1, color: AppTheme.menuLine, indent: 12, endIndent: 12);

Widget _menuLabel(String text) => Padding(
  padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
  child: Text(text.toUpperCase(), style: TextStyle(
    color: AppTheme.sidebarText,
    fontSize: 10,
    fontWeight: FontWeight.w600,
    letterSpacing: 0.8,
  )),
);



/// "Version 512 · Built 28 Oct 2026, 4:40 PM" — stamped by the web build
/// command (--dart-define=BUILD_NO=… --dart-define=BUILD_TIME=…).
String get webVersionLabel {
  const no = String.fromEnvironment('BUILD_NO');
  const at = String.fromEnvironment('BUILD_TIME');
  String built = at;
  final d = DateTime.tryParse(at);
  if (d != null) {
    const m = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    final h = d.hour % 12 == 0 ? 12 : d.hour % 12;
    built = '${d.day} ${m[d.month - 1]} ${d.year}, $h:${d.minute.toString().padLeft(2, '0')} ${d.hour < 12 ? 'AM' : 'PM'}';
  }
  return [
    if (no.isNotEmpty) 'Version $no',
    if (at.isNotEmpty) 'Built $built',
  ].join('  ·  ');
}


// ─── Icon-rail menu template ────────────────────────────────────────────────
// Same items, permissions and counters as every other menu: the rail is fed by
// _buildNavItems, so nothing about access control is duplicated here.

class _RailEntry {
  final String label;
  final IconData icon;
  final List<String> paths;
  final List<Widget> items;
  final int badge;
  final String? path; // single-screen entry (no panel)
  const _RailEntry(this.label, this.icon, this.paths, this.items, this.badge, this.path);
}

List<_RailEntry> _railEntries(List<Widget> navItems) {
  final out = <_RailEntry>[];
  for (final w in navItems) {
    if (w is _HoverNavMenu) {
      out.add(_RailEntry(w.label, w.icon, w.activePaths, w.items, w.badge, null));
    } else if (w is _DrawerNavMenu) {
      out.add(_RailEntry(w.label, w.icon, w.activePaths, w.items, w.badge, null));
    } else if (w is _NavBtn) {
      out.add(_RailEntry(w.label, w.icon, [w.path], const [], w.badge, w.path));
    }
  }
  return out;
}

const double _kRailWidth = 76;

String _railShort(String l) => const {
      'Manufacturing': 'Mfg', 'Intelligence': 'Intel', 'Operations': 'Ops', 'Financials': 'Finance',
      'Organizations': 'Orgs', 'Subscriptions': 'Plans', 'Lead Generation': 'Leads', 'Account Linking': 'Linking',
      'Logistics': 'Logistics', 'Dispatch Dashboard': 'Dispatch', 'Dispatch Orders': 'Orders', 'Logistics Reports': 'Reports',
    }[l] ?? l;

class _RailNav extends ConsumerWidget {
  final WebUser? user;
  final bool pinned;
  const _RailNav({this.user, this.pinned = false});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final location = GoRouterState.of(context).matchedLocation;
    final entries = _railEntries(_buildNavItems(context, ref, user, location));
    final open = ref.watch(railOpenProvider);
    final selected = pinned ? (open ?? _pinnedDefault(entries, location)) : open;
    return Container(
      width: _kRailWidth,
      decoration: BoxDecoration(color: AppTheme.sidebar, border: Border(right: BorderSide(color: AppTheme.menuLine))),
      child: Column(children: [
        const SizedBox(height: 10),
        Tooltip(
          message: 'Go to Dashboard',
          child: InkWell(
            onTap: () { ref.read(railOpenProvider.notifier).state = null; GoRouter.of(context).go('/dashboard'); },
            borderRadius: BorderRadius.circular(8),
            child: const Padding(padding: EdgeInsets.all(4), child: BrandLogo(size: 32)),
          ),
        ),
        const SizedBox(height: 8),
        Container(height: 1, margin: const EdgeInsets.symmetric(horizontal: 14), color: AppTheme.menuLine),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
            children: [
              for (final e in entries)
                _RailItem(
                  entry: e,
                  active: e.paths.any((p) => location == p || location.startsWith('$p/')),
                  open: selected == e.label,
                  onTap: () {
                    final n = ref.read(railOpenProvider.notifier);
                    if (e.path != null) { n.state = null; GoRouter.of(context).go(e.path!); return; }
                    n.state = pinned ? e.label : (n.state == e.label ? null : e.label);
                  },
                  onHover: () {
                    // While a panel is open, hovering another module switches to it.
                    final n = ref.read(railOpenProvider.notifier);
                    if (!pinned && n.state != null && e.path == null && n.state != e.label) n.state = e.label;
                  },
                ),
            ],
          ),
        ),
      ]),
    );
  }
}

class _RailItem extends StatelessWidget {
  final _RailEntry entry;
  final bool active, open;
  final VoidCallback onTap, onHover;
  const _RailItem({required this.entry, required this.active, required this.open, required this.onTap, required this.onHover});

  @override
  Widget build(BuildContext context) {
    final hi = active || open;
    return MouseRegion(
      onEnter: (_) => onHover(),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(12),
          hoverColor: AppTheme.menuHover,
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
            decoration: BoxDecoration(
              color: active ? AppTheme.primary : (open ? AppTheme.menuInk.withOpacity(0.12) : null),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Stack(clipBehavior: Clip.none, children: [
              Column(mainAxisSize: MainAxisSize.min, children: [
                Icon(entry.icon, size: 22, color: active ? Colors.white : (open ? AppTheme.menuInk : AppTheme.menuIcon)),
                const SizedBox(height: 3),
                SizedBox(
                  width: double.infinity,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(_railShort(entry.label), maxLines: 1,
                        style: TextStyle(fontSize: 10.5, fontWeight: hi ? FontWeight.w700 : FontWeight.w500,
                            color: active ? Colors.white : (open ? AppTheme.menuInk : AppTheme.sidebarText))),
                  ),
                ),
              ]),
              if (entry.badge > 0)
                Positioned(
                  top: -2, right: 4,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                    decoration: BoxDecoration(color: AppTheme.danger, borderRadius: BorderRadius.circular(9),
                        border: Border.all(color: AppTheme.sidebar, width: 1.5)),
                    child: Text(entry.badge > 99 ? '99+' : '${entry.badge}',
                        style: const TextStyle(color: Colors.white, fontSize: 9, fontWeight: FontWeight.w700)),
                  ),
                ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// Slim bar above the page when the icon rail is on: organisation, search,
/// menu switch, branch, attendance, notifications and the user menu.
class _RailTopBar extends ConsumerWidget {
  final WebUser? user;
  const _RailTopBar({this.user});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final modules = ref.watch(orgModulesProvider).valueOrNull ?? {};
    final show = _showFn(ref, user);
    return Container(
      height: 48,
      decoration: BoxDecoration(color: AppTheme.sidebar, border: Border(bottom: BorderSide(color: AppTheme.menuLine))),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(children: [
        if ((user?.orgName ?? '').isNotEmpty) const _OrgSwitcher(),
        const Spacer(),
        _searchButton(context, user, show),
        _navLayoutToggle(ref, NavLayout.side),
        const SizedBox(width: 4),
        _branchSelector(ref, modules),
        Container(width: 1, height: 26, color: AppTheme.menuLine),
        const WebAttendanceButton(), const NotificationBell(), _userMenu(context, ref, user, const Offset(0, 48)),
      ]),
    );
  }
}

/// The panel that opens beside the rail with the chosen module's screens.
class _RailFlyout extends ConsumerStatefulWidget {
  final WebUser? user;
  const _RailFlyout({this.user});
  @override
  ConsumerState<_RailFlyout> createState() => _RailFlyoutState();
}

class _RailFlyoutState extends ConsumerState<_RailFlyout> {
  String? _lastLoc;

  @override
  Widget build(BuildContext context) {
    final open = ref.watch(railOpenProvider);
    final location = GoRouterState.of(context).matchedLocation;
    // Close after navigating to another screen.
    if (_lastLoc != null && _lastLoc != location && open != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) ref.read(railOpenProvider.notifier).state = null;
      });
    }
    _lastLoc = location;
    if (open == null) return const SizedBox.shrink();
    final entries = _railEntries(_buildNavItems(context, ref, widget.user, location));
    final idx = entries.indexWhere((e) => e.label == open);
    if (idx < 0) return const SizedBox.shrink();
    final e = entries[idx];
    void close() => ref.read(railOpenProvider.notifier).state = null;
    return Positioned.fill(
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): close},
        child: Focus(
          child: Stack(children: [
            Positioned.fill(
              child: GestureDetector(behavior: HitTestBehavior.translucent, onTap: close, child: const SizedBox.expand()),
            ),
            Positioned(
              left: _kRailWidth, top: 0, bottom: 0, width: 268,
              child: Material(
                color: AppTheme.sidebarPanel,
                elevation: 14,
                child: _DockPanel(key: ValueKey(e.label), entry: e, onClose: close),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}


// ─── Menu style picker (per person) and the Launchpad template ───────────────

Future<void> _pickMenuStyle(BuildContext context, WidgetRef ref) async {
  final current = ref.read(userMenuPickProvider).valueOrNull ?? 'default';
  final picked = await showDialog<String>(
    context: context,
    builder: (ctx) => SimpleDialog(
      title: const Text('Menu style'),
      children: [
        for (final o in const [
          ('default', 'Use my organization\'s default'),
          ('classic', 'Classic: top bar or wide sidebar'),
          ('rail', 'Icon rail: slim icons with a side panel'),
          ('launchpad', 'Launchpad: Apps button with a grid of modules'),
          ('pinned', 'Pinned panel: icon rail with an always-open screen list'),
          ('drawer', 'Slide-over drawer: menu button opens over the page'),
          ('dock', 'Bottom dock: module icons along the bottom'),
          ('tabs', 'Screen tabs: icon rail plus tabs for open screens'),
        ])
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, o.$1),
            child: Row(children: [
              Icon(current == o.$1 ? Icons.radio_button_checked : Icons.radio_button_off, size: 18,
                  color: current == o.$1 ? AppTheme.primary : Colors.black45),
              const SizedBox(width: 10),
              Expanded(child: Text(o.$2)),
            ]),
          ),
        const Padding(
          padding: EdgeInsets.fromLTRB(24, 8, 24, 12),
          child: Text('Your choice is saved on your account and follows you to any computer. '
              'The top bar / sidebar button still switches the layout. These styles apply to the sidebar layout.',
              style: TextStyle(fontSize: 11.5, color: Colors.black54)),
        ),
      ],
    ),
  );
  if (picked == null || picked == current) return;
  try {
    final c = Supabase.instance.client;
    final uid = c.auth.currentUser?.id;
    if (uid == null) return;
    if (picked == 'default') {
      await c.from('user_menu_prefs').delete().eq('user_id', uid);
    } else {
      await c.from('user_menu_prefs').upsert({
        'user_id': uid, 'menu_template': picked, 'updated_at': DateTime.now().toUtc().toIso8601String(),
      });
    }
    ref.invalidate(userMenuPickProvider);
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Could not save your menu style. Ask your admin to run the menu-style SQL (563).')));
    }
  }
}

/// Slim bar for the Launchpad template: Apps button, where you are, then the usual tools.
class _LaunchTopBar extends ConsumerWidget {
  final WebUser? user;
  const _LaunchTopBar({this.user});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final modules = ref.watch(orgModulesProvider).valueOrNull ?? {};
    final show = _showFn(ref, user);
    final location = GoRouterState.of(context).matchedLocation;
    final entries = _railEntries(_buildNavItems(context, ref, user, location));
    final here = entries.where((e) => e.paths.any((p) => location == p || location.startsWith('$p/'))).toList();
    final open = ref.watch(launchOpenProvider);
    return Container(
      height: 52,
      decoration: BoxDecoration(color: AppTheme.sidebar, border: Border(bottom: BorderSide(color: AppTheme.menuLine))),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(children: [
        InkWell(
          onTap: () { ref.read(launchGroupProvider.notifier).state = null; ref.read(launchOpenProvider.notifier).state = !open; },
          borderRadius: BorderRadius.circular(10),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: open ? AppTheme.primary : AppTheme.menuInk.withOpacity(0.10),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.apps_rounded, size: 19, color: AppTheme.menuInk),
              SizedBox(width: 7),
              Text('Apps', style: TextStyle(color: AppTheme.menuInk, fontWeight: FontWeight.w700, fontSize: 13.5)),
            ]),
          ),
        ),
        const SizedBox(width: 12),
        if (here.isNotEmpty) ...[
          Icon(here.first.icon, size: 17, color: AppTheme.menuIcon),
          const SizedBox(width: 6),
          Flexible(child: Text(here.first.label, overflow: TextOverflow.ellipsis,
              style: TextStyle(color: AppTheme.menuInk, fontWeight: FontWeight.w600, fontSize: 14))),
        ],
        const Spacer(),
        if ((user?.orgName ?? '').isNotEmpty) const _OrgSwitcher(),
        _searchButton(context, user, show),
        _navLayoutToggle(ref, NavLayout.side),
        const SizedBox(width: 4),
        _branchSelector(ref, modules),
        Container(width: 1, height: 26, color: AppTheme.menuLine),
        const WebAttendanceButton(), const NotificationBell(), _userMenu(context, ref, user, const Offset(0, 48)),
      ]),
    );
  }
}

/// The Launchpad screen: a grid of module tiles; a tile opens that module's screens.
class _LaunchOverlay extends ConsumerStatefulWidget {
  final WebUser? user;
  const _LaunchOverlay({this.user});
  @override
  ConsumerState<_LaunchOverlay> createState() => _LaunchOverlayState();
}

class _LaunchOverlayState extends ConsumerState<_LaunchOverlay> {
  String? _lastLoc;

  @override
  Widget build(BuildContext context) {
    final open = ref.watch(launchOpenProvider);
    final group = ref.watch(launchGroupProvider);
    final location = GoRouterState.of(context).matchedLocation;
    if (_lastLoc != null && _lastLoc != location && open) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ref.read(launchOpenProvider.notifier).state = false;
        ref.read(launchGroupProvider.notifier).state = null;
      });
    }
    _lastLoc = location;
    if (!open) return const SizedBox.shrink();

    void close() {
      ref.read(launchOpenProvider.notifier).state = false;
      ref.read(launchGroupProvider.notifier).state = null;
    }

    final entries = _railEntries(_buildNavItems(context, ref, widget.user, location));
    final g = group == null ? null : entries.where((e) => e.label == group).firstOrNull;
    final narrow = MediaQuery.of(context).size.width < 900;

    return Positioned.fill(
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): () { if (g != null) { ref.read(launchGroupProvider.notifier).state = null; } else { close(); } }},
        child: Focus(
          autofocus: g != null,
          child: Stack(children: [
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque, onTap: close,
                child: Container(color: Colors.black.withOpacity(0.55)),
              ),
            ),
            Positioned(
              top: 56, left: 0, right: 0,
              child: Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: 980, maxHeight: MediaQuery.of(context).size.height - 80),
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: narrow ? 12 : 24),
                    child: Material(
                      color: AppTheme.sidebarPanel,
                      elevation: 18,
                      borderRadius: BorderRadius.circular(16),
                      clipBehavior: Clip.antiAlias,
                      child: g != null ? _group(g, close) : _grid(entries, location, close),
                    ),
                  ),
                ),
              ),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _grid(List<_RailEntry> entries, String location, VoidCallback close) {
    return _MenuFinder(
      entries: entries, location: location, onClose: close, hint: 'Find a module or screen  (↑ ↓ Tab, Enter)',
      pad: const EdgeInsets.fromLTRB(20, 18, 20, 10),
      normal: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 6, 20, 22),
        child: Wrap(spacing: 12, runSpacing: 12, children: [
          for (final e in entries)
            _LaunchTile(
              entry: e,
              active: e.paths.any((p) => location == p || location.startsWith('$p/')),
              onTap: () {
                if (e.path != null) { close(); GoRouter.of(context).go(e.path!); return; }
                ref.read(launchGroupProvider.notifier).state = e.label;
              },
            ),
        ]),
      ),
    );
  }

  Widget _group(_RailEntry g, VoidCallback close) {
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(10, 12, 14, 8),
        child: Row(children: [
          IconButton(
            tooltip: 'Back to all modules',
            onPressed: () => ref.read(launchGroupProvider.notifier).state = null,
            icon: Icon(Icons.arrow_back, color: AppTheme.menuIconDim, size: 20),
          ),
          Icon(g.icon, size: 19, color: AppTheme.menuIconDim),
          const SizedBox(width: 10),
          Expanded(child: Text(g.label, style: TextStyle(color: AppTheme.menuInk, fontSize: 16, fontWeight: FontWeight.w700))),
          IconButton(onPressed: close, icon: Icon(Icons.close, color: AppTheme.menuIconFaint, size: 20)),
        ]),
      ),
      Divider(height: 1, color: AppTheme.menuLine),
      Flexible(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: _DockPanel(key: ValueKey(g.label), entry: g, onClose: close, showHeader: false),
        ),
      ),
    ]);
  }
}

class _LaunchTile extends StatelessWidget {
  final _RailEntry entry;
  final bool active;
  final VoidCallback onTap;
  const _LaunchTile({required this.entry, required this.active, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      hoverColor: AppTheme.menuHover,
      child: Container(
        width: 140, height: 104,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: AppTheme.menuInk.withOpacity(active ? 0.12 : 0.05),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: active ? AppTheme.primary : AppTheme.menuLine, width: active ? 1.6 : 1),
        ),
        child: Stack(clipBehavior: Clip.none, children: [
          Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            Container(
              width: 42, height: 42,
              decoration: BoxDecoration(color: AppTheme.primary.withOpacity(active ? 1 : 0.85), borderRadius: BorderRadius.circular(12)),
              child: Icon(entry.icon, size: 22, color: Colors.white),
            ),
            const SizedBox(height: 8),
            Text(entry.label, maxLines: 2, textAlign: TextAlign.center, overflow: TextOverflow.ellipsis,
                style: TextStyle(color: AppTheme.menuInk, fontSize: 12.5, fontWeight: FontWeight.w600)),
          ]),
          if (entry.badge > 0)
            Positioned(
              top: -2, right: -2,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                decoration: BoxDecoration(color: AppTheme.danger, borderRadius: BorderRadius.circular(10)),
                child: Text(entry.badge > 99 ? '99+' : '${entry.badge}',
                    style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.w700)),
              ),
            ),
        ]),
      ),
    );
  }
}


// ─── More templates: pinned panel, slide-over drawer, bottom dock, screen tabs ───

List<Widget> _globalOverlays() => const [
      GlobalJobAlert(), GlobalTransferAlert(), GlobalPoRejectAlert(), GlobalSosAlert(), UserRemindersEngine(),
      GlobalBadgeSync(), FloatingAlertsHost(), FirstLoginTour(), StationMaster(), SupportButtons(),
    ];

bool _entryActive(_RailEntry e, String location) => e.paths.any((p) => location == p || location.startsWith('$p/'));

String? _pinnedDefault(List<_RailEntry> entries, String location) {
  for (final e in entries) { if (e.items.isNotEmpty && _entryActive(e, location)) return e.label; }
  for (final e in entries) { if (e.items.isNotEmpty) return e.label; }
  return null;
}

/// Pinned panel: the screens of the chosen module, always open beside the rail.
class _PinnedPanel extends ConsumerStatefulWidget {
  final WebUser? user;
  const _PinnedPanel({this.user});
  @override
  ConsumerState<_PinnedPanel> createState() => _PinnedPanelState();
}

class _PinnedPanelState extends ConsumerState<_PinnedPanel> {
  String? _lastLoc;
  @override
  Widget build(BuildContext context) {
    final location = GoRouterState.of(context).matchedLocation;
    if (_lastLoc != null && _lastLoc != location) {
      // After opening a screen, follow the module you are in.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) ref.read(railOpenProvider.notifier).state = null;
      });
    }
    _lastLoc = location;
    final entries = _railEntries(_buildNavItems(context, ref, widget.user, location));
    final label = ref.watch(railOpenProvider) ?? _pinnedDefault(entries, location);
    final e = entries.where((x) => x.label == label).firstOrNull;
    if (e == null) return const SizedBox.shrink();
    return Container(
      width: 232,
      decoration: BoxDecoration(color: AppTheme.sidebarPanel, border: Border(right: BorderSide(color: AppTheme.menuLine))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        // Search box + keyboard (↑ ↓ Tab, Enter) like the dock; focus only when you click into it.
        Expanded(
          child: Material(
            color: Colors.transparent,
            child: _DockPanel(key: ValueKey(e.label), entry: e, autoFocus: false),
          ),
        ),
      ]),
    );
  }
}

/// Slim top bar for the drawer and dock styles: a leading widget, where you are, then the usual tools.
class _SimpleTopBar extends ConsumerWidget {
  final WebUser? user;
  final Widget leading;
  const _SimpleTopBar({this.user, required this.leading});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final modules = ref.watch(orgModulesProvider).valueOrNull ?? {};
    final show = _showFn(ref, user);
    final location = GoRouterState.of(context).matchedLocation;
    final entries = _railEntries(_buildNavItems(context, ref, user, location));
    final here = entries.where((e) => _entryActive(e, location)).toList();
    return Container(
      height: 52,
      decoration: BoxDecoration(color: AppTheme.sidebar, border: Border(bottom: BorderSide(color: AppTheme.menuLine))),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(children: [
        leading,
        const SizedBox(width: 12),
        if (here.isNotEmpty) ...[
          Icon(here.first.icon, size: 17, color: AppTheme.menuIcon),
          const SizedBox(width: 6),
          Flexible(child: Text(here.first.label, overflow: TextOverflow.ellipsis,
              style: TextStyle(color: AppTheme.menuInk, fontWeight: FontWeight.w600, fontSize: 14))),
        ],
        const Spacer(),
        if ((user?.orgName ?? '').isNotEmpty) const _OrgSwitcher(),
        _searchButton(context, user, show),
        _navLayoutToggle(ref, NavLayout.side),
        const SizedBox(width: 4),
        _branchSelector(ref, modules),
        Container(width: 1, height: 26, color: AppTheme.menuLine),
        const WebAttendanceButton(), const NotificationBell(), _userMenu(context, ref, user, const Offset(0, 48)),
      ]),
    );
  }
}

class _DrawerButton extends ConsumerWidget {
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Tooltip(
      message: 'Menu',
      child: InkWell(
        onTap: () {
          ref.read(launchGroupProvider.notifier).state = null;
          ref.read(launchOpenProvider.notifier).state = !ref.read(launchOpenProvider);
        },
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(color: AppTheme.menuInk.withOpacity(0.10), borderRadius: BorderRadius.circular(10)),
          child: Icon(Icons.menu_rounded, size: 20, color: AppTheme.menuInk),
        ),
      ),
    );
  }
}

/// Slide-over drawer: the whole menu opens over the page; modules expand in place.
class _DrawerOverlay extends ConsumerStatefulWidget {
  final WebUser? user;
  const _DrawerOverlay({this.user});
  @override
  ConsumerState<_DrawerOverlay> createState() => _DrawerOverlayState();
}

class _DrawerOverlayState extends ConsumerState<_DrawerOverlay> {
  String? _lastLoc;
  @override
  Widget build(BuildContext context) {
    final open = ref.watch(launchOpenProvider);
    final expanded = ref.watch(launchGroupProvider);
    final location = GoRouterState.of(context).matchedLocation;
    void close() {
      ref.read(launchOpenProvider.notifier).state = false;
      ref.read(launchGroupProvider.notifier).state = null;
    }
    if (_lastLoc != null && _lastLoc != location && open) {
      WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) close(); });
    }
    _lastLoc = location;
    if (!open) return const SizedBox.shrink();
    final entries = _railEntries(_buildNavItems(context, ref, widget.user, location));
    return Positioned.fill(
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): close},
        child: Focus(
          autofocus: true,
          child: Stack(children: [
            Positioned.fill(
              child: GestureDetector(onTap: close, behavior: HitTestBehavior.opaque,
                  child: Container(color: Colors.black.withOpacity(0.5))),
            ),
            Positioned(
              left: 0, top: 0, bottom: 0, width: 288,
              child: Material(
                color: AppTheme.sidebarPanel, elevation: 18,
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 14, 8, 10),
                    child: Row(children: [
                      const BrandLogo(size: 28),
                      const SizedBox(width: 10),
                      Expanded(child: Text('Menu', style: TextStyle(color: AppTheme.menuInk, fontSize: 16, fontWeight: FontWeight.w700))),
                      IconButton(onPressed: close, icon: Icon(Icons.close, color: AppTheme.menuIconFaint, size: 20)),
                    ]),
                  ),
                  Divider(height: 1, color: AppTheme.menuLine),
                  Expanded(
                    child: _MenuFinder(
                      entries: entries, location: location, onClose: close, hint: 'Find a screen  (↑ ↓ Tab, Enter)',
                      normal: ListView(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                      children: [
                        for (final e in entries) ...[
                          InkWell(
                            borderRadius: BorderRadius.circular(8),
                            onTap: () {
                              if (e.path != null) { close(); GoRouter.of(context).go(e.path!); return; }
                              ref.read(launchGroupProvider.notifier).state = expanded == e.label ? null : e.label;
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                              decoration: BoxDecoration(
                                color: _entryActive(e, location) ? AppTheme.menuInk.withOpacity(0.10) : null,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Row(children: [
                                Icon(e.icon, size: 19, color: _entryActive(e, location) ? AppTheme.menuInk : AppTheme.menuIcon),
                                const SizedBox(width: 12),
                                Expanded(child: Text(e.label, style: TextStyle(
                                    color: _entryActive(e, location) ? AppTheme.menuInk : AppTheme.sidebarText,
                                    fontSize: 13.5, fontWeight: FontWeight.w600))),
                                if (e.badge > 0)
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                                    decoration: BoxDecoration(color: AppTheme.danger, borderRadius: BorderRadius.circular(10)),
                                    child: Text(e.badge > 99 ? '99+' : '${e.badge}',
                                        style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.w700)),
                                  ),
                                if (e.path == null)
                                  Icon(expanded == e.label ? Icons.expand_less : Icons.expand_more, size: 18, color: AppTheme.menuIconFaint),
                              ]),
                            ),
                          ),
                          if (expanded == e.label)
                            Padding(
                              padding: const EdgeInsets.only(left: 10, bottom: 6),
                              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: e.items),
                            ),
                        ],
                      ],
                    ),
                    ),
                  ),
                ]),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

/// Bottom dock: module icons in a floating bar; a module opens its screens just above it.
class _DockBar extends ConsumerStatefulWidget {
  final WebUser? user;
  const _DockBar({this.user});
  @override
  ConsumerState<_DockBar> createState() => _DockBarState();
}

class _DockBarState extends ConsumerState<_DockBar> {
  String? _lastLoc;
  Widget _dockRow(List<_RailEntry> entries, String location, String? open, bool fits) {
    const w = 74.0;
    final row = Row(mainAxisSize: MainAxisSize.min, children: [
      for (final e in entries)
        SizedBox(
          width: w,
          child: _RailItem(
            entry: e,
            active: _entryActive(e, location),
            open: open == e.label,
            onHover: () {},
            onTap: () {
              final n = ref.read(railOpenProvider.notifier);
              if (e.path != null) { n.state = null; GoRouter.of(context).go(e.path!); return; }
              n.state = n.state == e.label ? null : e.label;
            },
          ),
        ),
    ]);
    return fits ? row : SingleChildScrollView(scrollDirection: Axis.horizontal, child: row);
  }
  @override
  Widget build(BuildContext context) {
    final location = GoRouterState.of(context).matchedLocation;
    final open = ref.watch(railOpenProvider);
    void close() => ref.read(railOpenProvider.notifier).state = null;
    if (_lastLoc != null && _lastLoc != location && open != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) close(); });
    }
    _lastLoc = location;
    final entries = _railEntries(_buildNavItems(context, ref, widget.user, location));
    final sel = entries.where((e) => e.label == open).firstOrNull;
    final size = MediaQuery.of(context).size;
    return Positioned.fill(
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): close},
        child: Focus(
          child: Stack(children: [
            if (sel != null)
              Positioned.fill(child: GestureDetector(behavior: HitTestBehavior.translucent, onTap: close, child: const SizedBox.expand())),
            if (sel != null && sel.items.isNotEmpty)
              Positioned(
                left: 0, right: 0, bottom: 78,
                child: Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: 300, maxHeight: size.height * 0.62),
                    child: Material(
                      color: AppTheme.sidebarPanel, elevation: 16, borderRadius: BorderRadius.circular(14),
                      clipBehavior: Clip.antiAlias,
                      child: _DockPanel(key: ValueKey(sel.label), entry: sel, onClose: close),
                    ),
                  ),
                ),
              ),
            Positioned(
              left: 0, right: 0, bottom: 10,
              child: Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: size.width - 24),
                  child: Material(
                    color: AppTheme.sidebar, elevation: 12, borderRadius: BorderRadius.circular(18),
                    child: Container(
                      decoration: BoxDecoration(borderRadius: BorderRadius.circular(18), border: Border.all(color: AppTheme.menuLine)),
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                      child: _dockRow(entries, location, open, entries.length * 74.0 + 16 <= size.width - 24),
                    ),
                  ),
                ),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

/// Open screens, browser-style: every screen you visit gets a tab you can jump back to.
final openTabsProvider = StateProvider<List<String>>((ref) => const []);

String _tabTitle(String loc) {
  final path = loc.split('?').first;
  final segs = path.split('/').where((x) => x.isNotEmpty).toList();
  if (segs.isEmpty) return 'Home';
  var seg = segs.last;
  final looksId = RegExp(r'^(?:[0-9a-fA-F-]{16,}|\d+)$');
  if (looksId.hasMatch(seg) && segs.length > 1) seg = segs[segs.length - 2];
  return seg.split(RegExp(r'[-_]')).where((w) => w.isNotEmpty)
      .map((w) => w[0].toUpperCase() + w.substring(1)).join(' ');
}

class _ScreenTabsBar extends ConsumerStatefulWidget {
  const _ScreenTabsBar();
  @override
  ConsumerState<_ScreenTabsBar> createState() => _ScreenTabsBarState();
}

class _ScreenTabsBarState extends ConsumerState<_ScreenTabsBar> {
  @override
  Widget build(BuildContext context) {
    final cur = GoRouterState.of(context).uri.toString();
    final tabs = ref.watch(openTabsProvider);
    if (!tabs.contains(cur)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final n = ref.read(openTabsProvider.notifier);
        if (n.state.contains(cur)) return;
        final next = [...n.state, cur];
        n.state = next.length > 8 ? next.sublist(next.length - 8) : next;
      });
    }
    final shown = tabs.contains(cur) ? tabs : [...tabs, cur];
    return Container(
      height: 38,
      color: const Color(0xFFE2E8F0),
      padding: const EdgeInsets.only(left: 8, top: 5),
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          for (final t in shown)
            Padding(
              padding: const EdgeInsets.only(right: 3),
              child: InkWell(
                borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
                onTap: () => GoRouter.of(context).go(t),
                child: Container(
                  constraints: const BoxConstraints(maxWidth: 200),
                  padding: const EdgeInsets.only(left: 12, right: 4),
                  decoration: BoxDecoration(
                    color: t == cur ? Colors.white : Colors.transparent,
                    borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
                  ),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Flexible(child: Text(_tabTitle(t), overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12.5, fontWeight: t == cur ? FontWeight.w700 : FontWeight.w500,
                            color: t == cur ? const Color(0xFF0F172A) : const Color(0xFF475569)))),
                    InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () {
                        final n = ref.read(openTabsProvider.notifier);
                        final list = [...shown]..remove(t);
                        n.state = list;
                        if (t == cur) GoRouter.of(context).go(list.isEmpty ? '/dashboard' : list.last);
                      },
                      child: const Padding(padding: EdgeInsets.all(6), child: Icon(Icons.close, size: 14, color: Color(0xFF64748B))),
                    ),
                  ]),
                ),
              ),
            ),
        ],
      ),
    );
  }
}


/// A search box over ALL screens (every module) with keyboard control: type to filter, ↑ ↓ / Tab to move,
/// Enter to open. With nothing typed it shows [normal] (the usual module list / grid).
class _MenuFinder extends StatefulWidget {
  final List<_RailEntry> entries;
  final String location, hint;
  final VoidCallback onClose;
  final Widget normal;
  final EdgeInsets pad;
  const _MenuFinder({required this.entries, required this.location, required this.onClose, required this.normal,
      this.hint = 'Find a screen', this.pad = const EdgeInsets.fromLTRB(12, 10, 12, 8)});
  @override
  State<_MenuFinder> createState() => _MenuFinderState();
}

class _MenuFinderState extends State<_MenuFinder> {
  final _ctrl = TextEditingController();
  final _focus = FocusNode();
  String _q = '';
  int _sel = 0;
  List<GlobalKey> _keys = [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _focus.requestFocus(); });
    Future.delayed(const Duration(milliseconds: 120), () { if (mounted && !_focus.hasFocus) _focus.requestFocus(); });
  }

  @override
  void dispose() { _ctrl.dispose(); _focus.dispose(); super.dispose(); }

  List<_MenuItemW> get _leaves {
    final q = _q.trim();
    if (q.isEmpty) return const [];
    final k = q.toLowerCase();
    final out = <_MenuItemW>[];
    final seen = <String>{};
    void add(Iterable<Widget> l) { for (final w in l) { if (w is _MenuItemW && seen.add(w.path)) out.add(w); } }
    for (final e in widget.entries) {
      final hit = e.label.toLowerCase().contains(k);
      if (e.path != null) {
        if (hit) add([_MenuItemW(label: e.label, icon: e.icon, path: e.path!, location: widget.location)]);
        continue;
      }
      add(_filterMenuItems(e.items, hit ? '' : q)); // a module's name matches → all its screens
    }
    return out;
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent ev) {
    if (ev is KeyUpEvent) return KeyEventResult.ignored;
    final leaves = _leaves;
    if (leaves.isEmpty) return KeyEventResult.ignored;
    final k = ev.logicalKey;
    int move(int d) => (_sel + d + leaves.length) % leaves.length;
    if (k == LogicalKeyboardKey.arrowDown || (k == LogicalKeyboardKey.tab && !HardwareKeyboard.instance.isShiftPressed)) {
      setState(() => _sel = move(1)); _reveal(); return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowUp || k == LogicalKeyboardKey.tab) {
      setState(() => _sel = move(-1)); _reveal(); return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.enter || k == LogicalKeyboardKey.numpadEnter) {
      final w = leaves[_sel.clamp(0, leaves.length - 1)];
      final r = GoRouter.of(context);
      widget.onClose();
      r.go(w.path);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _sel >= _keys.length) return;
      final c = _keys[_sel].currentContext;
      if (c != null) Scrollable.ensureVisible(c, duration: const Duration(milliseconds: 80), alignment: 0.5);
    });
  }

  @override
  Widget build(BuildContext context) {
    final searching = _q.trim().isNotEmpty;
    final leaves = _leaves;
    if (_sel >= leaves.length) _sel = 0;
    if (_keys.length != leaves.length) _keys = List.generate(leaves.length, (_) => GlobalKey());
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: widget.pad,
        child: Focus(
          onKeyEvent: _onKey,
          child: TextField(
            controller: _ctrl,
            focusNode: _focus,
            autofocus: true,
            onChanged: (v) => setState(() { _q = v; _sel = 0; }),
            style: TextStyle(color: AppTheme.menuInk, fontSize: 13),
            decoration: InputDecoration(
              hintText: widget.hint,
              hintStyle: TextStyle(color: AppTheme.menuFaint, fontSize: 13),
              prefixIcon: Icon(Icons.search, size: 17, color: AppTheme.menuIconFaint),
              suffixIcon: searching
                  ? IconButton(
                      icon: Icon(Icons.close, size: 15, color: AppTheme.menuIconFaint),
                      onPressed: () { _ctrl.clear(); setState(() { _q = ''; _sel = 0; }); })
                  : null,
              isDense: true, filled: true, fillColor: AppTheme.menuHover,
              contentPadding: const EdgeInsets.symmetric(vertical: 9),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(9), borderSide: BorderSide.none),
            ),
          ),
        ),
      ),
      Flexible(
        child: !searching
            ? widget.normal
            : leaves.isEmpty
                ? Padding(padding: const EdgeInsets.all(20), child: Text('No screen matches', style: TextStyle(color: AppTheme.menuFaint, fontSize: 13)))
                : SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(8, 4, 8, 12),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      for (var i = 0; i < leaves.length; i++)
                        KeyedSubtree(
                          key: _keys[i],
                          child: _MenuItemW(
                            label: leaves[i].label, icon: leaves[i].icon, path: leaves[i].path, location: leaves[i].location,
                            badge: leaves[i].badge, selected: i == _sel, onPicked: widget.onClose,
                          ),
                        ),
                    ]),
                  ),
      ),
    ]);
  }
}

/// The dock's popover: module name, a search box, and the (filtered) screens.
class _DockPanel extends StatefulWidget {
  final _RailEntry entry;
  final VoidCallback? onClose; // null: an always-open panel (Pinned), no close button
  final bool showHeader, autoFocus;
  const _DockPanel({super.key, required this.entry, this.onClose, this.showHeader = true, this.autoFocus = true});
  @override
  State<_DockPanel> createState() => _DockPanelState();
}

class _DockPanelState extends State<_DockPanel> {
  final _ctrl = TextEditingController();
  final _focus = FocusNode();
  String _q = '';
  bool _kb = false; // arrow/Tab used: show a flat, selectable list
  int _sel = 0;
  List<GlobalKey> _keys = [];

  @override
  void initState() {
    super.initState();
    // Typing right after opening a module goes straight into the search box.
    if (!widget.autoFocus) return;
    WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _focus.requestFocus(); });
    Future.delayed(const Duration(milliseconds: 120), () { if (mounted && !_focus.hasFocus) _focus.requestFocus(); });
  }

  @override
  void dispose() { _ctrl.dispose(); _focus.dispose(); super.dispose(); }

  List<Widget> get _leaves => _filterMenuItems(widget.entry.items, _q.trim());

  KeyEventResult _onKey(FocusNode node, KeyEvent ev) {
    if (ev is KeyUpEvent) return KeyEventResult.ignored;
    final k = ev.logicalKey;
    final leaves = _leaves;
    int move(int d) => leaves.isEmpty ? 0 : (_sel + d + leaves.length) % leaves.length;
    if (k == LogicalKeyboardKey.arrowDown || (k == LogicalKeyboardKey.tab && !HardwareKeyboard.instance.isShiftPressed)) {
      setState(() { _kb = true; _sel = (_kb && _sel < leaves.length) ? move(1) : 0; });
      _reveal();
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowUp || k == LogicalKeyboardKey.tab) {
      setState(() { _kb = true; _sel = move(-1); });
      _reveal();
      return KeyEventResult.handled;
    }
    if ((k == LogicalKeyboardKey.enter || k == LogicalKeyboardKey.numpadEnter) && (_kb || _q.trim().isNotEmpty) && leaves.isNotEmpty) {
      final w = leaves[_sel.clamp(0, leaves.length - 1)];
      if (w is _MenuItemW) { final r = GoRouter.of(context); widget.onClose?.call(); r.go(w.path); }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _sel >= _keys.length) return;
      final c = _keys[_sel].currentContext;
      if (c != null) Scrollable.ensureVisible(c, duration: const Duration(milliseconds: 80), alignment: 0.5);
    });
  }

  @override
  Widget build(BuildContext context) {
    final e = widget.entry;
    final searching = _q.trim().isNotEmpty;
    final flat = searching || _kb;
    final leaves = flat ? _leaves : const <Widget>[];
    if (_sel >= leaves.length) _sel = 0;
    if (_keys.length != leaves.length) _keys = List.generate(leaves.length, (_) => GlobalKey());
    final List<Widget> list = flat
        ? [
            for (var i = 0; i < leaves.length; i++)
              KeyedSubtree(
                key: _keys[i],
                child: () {
                  final w = leaves[i] as _MenuItemW;
                  return i == _sel
                      ? _MenuItemW(label: w.label, icon: w.icon, path: w.path, location: w.location, badge: w.badge, selected: true)
                      : w;
                }(),
              ),
          ]
        : e.items;
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (widget.showHeader)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 6),
          child: Row(children: [
            Icon(e.icon, size: 17, color: AppTheme.menuIconDim),
            const SizedBox(width: 8),
            Expanded(child: Text(e.label, style: TextStyle(color: AppTheme.menuInk, fontSize: 14, fontWeight: FontWeight.w700))),
            if (widget.onClose != null)
              InkWell(onTap: widget.onClose, child: Padding(padding: const EdgeInsets.all(4), child: Icon(Icons.close, size: 17, color: AppTheme.menuIconFaint))),
          ]),
        )
      else
        const SizedBox(height: 10),
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        child: Focus(
          onKeyEvent: _onKey,
          child: TextField(
            controller: _ctrl,
            focusNode: _focus,
            autofocus: widget.autoFocus,
            onChanged: (v) => setState(() { _q = v; _sel = 0; }),
            style: TextStyle(color: AppTheme.menuInk, fontSize: 13),
            decoration: InputDecoration(
              hintText: 'Find a screen in ${e.label}  (↑ ↓ Tab, Enter)',
              hintStyle: TextStyle(color: AppTheme.menuFaint, fontSize: 13),
              prefixIcon: Icon(Icons.search, size: 17, color: AppTheme.menuIconFaint),
              suffixIcon: searching
                  ? IconButton(
                      icon: Icon(Icons.close, size: 15, color: AppTheme.menuIconFaint),
                      onPressed: () { _ctrl.clear(); setState(() { _q = ''; _sel = 0; }); })
                  : null,
              isDense: true, filled: true, fillColor: AppTheme.menuHover,
              contentPadding: const EdgeInsets.symmetric(vertical: 9),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(9), borderSide: BorderSide.none),
            ),
          ),
        ),
      ),
      Divider(height: 1, color: AppTheme.menuLine),
      Flexible(
        child: (flat && list.isEmpty)
            ? Padding(padding: const EdgeInsets.all(20), child: Text('No screen matches', style: TextStyle(color: AppTheme.menuFaint, fontSize: 13)))
            : SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: list),
              ),
      ),
    ]);
  }
}


// ─── Menu colours (per person) ───────────────────────────────────────────────

double _contrast(Color a, Color b) {
  final l1 = a.computeLuminance(), l2 = b.computeLuminance();
  final hi = l1 > l2 ? l1 : l2, lo = l1 > l2 ? l2 : l1;
  return (hi + 0.05) / (lo + 0.05);
}

Future<void> _pickMenuColors(BuildContext context, WidgetRef ref) async {
  final cur = ref.read(menuColorsProvider).valueOrNull ?? const <String, String?>{};
  String? bg = cur['bg'], tx = cur['text'], ic = cur['icon'];
  const bgs = ['111B33', '0B0F1A', '1F2937', '1E3A5F', '0F3A3F', '14301F', '2E1A47', '3A1220', 'E5E7EB', 'FFFFFF'];
  const txs = ['FFFFFF', 'E2E8F0', 'FDE68A', 'A7F3D0', 'BAE6FD', 'FBCFE8', '0F172A', '334155'];
  const ics = ['94A3B8', 'FFFFFF', '60A5FA', '34D399', 'FBBF24', 'F472B6', 'A78BFA', '475569'];
  final saved = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(builder: (ctx, setS) {
      Widget row(String title, List<String> opts, String? value, void Function(String?) set) {
        final hexCtrl = TextEditingController(text: value ?? '');
        return Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
              for (final h in opts)
                InkWell(
                  onTap: () => setS(() => set(h)),
                  borderRadius: BorderRadius.circular(16),
                  child: Container(
                    width: 28, height: 28,
                    decoration: BoxDecoration(
                      color: _hexColor(h), shape: BoxShape.circle,
                      border: Border.all(color: value?.toUpperCase() == h ? AppTheme.primary : Colors.black26, width: value?.toUpperCase() == h ? 3 : 1),
                    ),
                  ),
                ),
              SizedBox(
                width: 96,
                child: TextField(
                  controller: hexCtrl,
                  maxLength: 6,
                  style: const TextStyle(fontSize: 12.5),
                  decoration: const InputDecoration(isDense: true, counterText: '', prefixText: '#', hintText: 'custom',
                      border: OutlineInputBorder(), contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 8)),
                  onChanged: (v) {
                    if (RegExp(r'^[0-9A-Fa-f]{6}$').hasMatch(v)) setS(() => set(v.toUpperCase()));
                  },
                ),
              ),
              if (value != null)
                TextButton(onPressed: () => setS(() => set(null)), child: const Text('Standard', style: TextStyle(fontSize: 12))),
            ]),
          ]),
        );
      }

      final pbg = _hexColor(bg) ?? const Color(0xFF111B33);
      final ptx = _hexColor(tx) ?? Colors.white;
      final pdim = tx == null ? Colors.white70 : ptx.withOpacity(0.74);
      final pic = _hexColor(ic) ?? (tx == null ? const Color(0xFF94A3B8) : ptx.withOpacity(0.68));
      final poor = _contrast(pbg, ptx) < 3;
      return AlertDialog(
        title: const Text('Menu colours'),
        content: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(color: pbg, borderRadius: BorderRadius.circular(10)),
                child: Column(children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    decoration: BoxDecoration(color: AppTheme.primary.withOpacity(0.25), borderRadius: BorderRadius.circular(8)),
                    child: Row(children: [
                      Icon(Icons.shopping_cart_outlined, size: 17, color: ptx),
                      const SizedBox(width: 10),
                      Text('Sales (current)', style: TextStyle(color: ptx, fontWeight: FontWeight.w700, fontSize: 13)),
                    ]),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    child: Row(children: [
                      Icon(Icons.inventory_2_outlined, size: 17, color: pic),
                      const SizedBox(width: 10),
                      Text('Inventory', style: TextStyle(color: pdim, fontSize: 13)),
                    ]),
                  ),
                ]),
              ),
              if (poor)
                const Padding(
                  padding: EdgeInsets.only(top: 6),
                  child: Text('These colours may be hard to read together.', style: TextStyle(fontSize: 12, color: Color(0xFFB45309))),
                ),
              const SizedBox(height: 14),
              row('Menu background', bgs, bg, (v) => bg = v),
              row('Menu text', txs, tx, (v) => tx = v),
              row('Menu icons', ics, ic, (v) => ic = v),
              const Text('Only the menu changes; the rest of Opstation stays the same. '
                  'Saved on your account, so it follows you to any computer.',
                  style: TextStyle(fontSize: 11.5, color: Colors.black54)),
            ]),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, null), child: const Text('Cancel')),
          TextButton(onPressed: () => setS(() { bg = null; tx = null; ic = null; }), child: const Text('Reset all')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
        ],
      );
    }),
  );
  if (saved != true) return;
  try {
    final c = Supabase.instance.client;
    final uid = c.auth.currentUser?.id;
    if (uid == null) return;
    if (bg == null && tx == null && ic == null) {
      await c.from('user_theme_prefs').delete().eq('user_id', uid);
    } else {
      await c.from('user_theme_prefs').upsert({
        'user_id': uid, 'menu_bg': bg, 'menu_text': tx, 'menu_icon': ic,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      });
    }
    ref.invalidate(menuColorsProvider);
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Could not save your menu colours. Ask your admin to run the menu-colours SQL (566).')));
    }
  }
}
