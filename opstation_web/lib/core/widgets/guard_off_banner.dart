import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../features/auth/auth_controller.dart';

/// Admin-only reminder while a safety guard is relaxed (Delivery Orders without stock),
/// so it is not left on and forgotten.
class GuardOffBanner extends ConsumerStatefulWidget {
  const GuardOffBanner();
  @override
  ConsumerState<GuardOffBanner> createState() => GuardOffBannerState();
}

class GuardOffBannerState extends ConsumerState<GuardOffBanner> {
  String? _scope; // null = guard is on (nothing to show)
  String? _loadedFor;
  String? _err;

  @override
  void initState() {
    super.initState();
    _load();
  }

  // The signed-in user can arrive after this widget is built (invite / multi-org
  // logins), so look again whenever the company changes.
  void _maybeReload(WebUser? u) {
    final id = u == null ? null : '${u.orgId}|${u.role.name}';
    if (id == null || id == _loadedFor) return;
    WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _load(); });
  }

  Future<void> _load() async {
    final u = ref.read(currentUserProvider);
    if (u == null || u.orgId == null) return;
    _loadedFor = '${u.orgId}|${u.role.name}';
    if (u.role != WebUserRole.masterAdmin && u.role != WebUserRole.superAdmin && u.role != WebUserRole.admin) return;
    try {
      final cfg = await Supabase.instance.client.from('app_config').select('key, value, branch_id')
          .eq('org_id', u.orgId!)
          .inFilter('key', ['org.do_allow_no_stock', 'org.do_no_stock_groups']);
      final m = {for (final r in cfg as List) if (r['branch_id'] == null || '${r['branch_id']}'.isEmpty) '${r['key']}': '${r['value'] ?? ''}'.trim()};
      if (m['org.do_allow_no_stock'] != 'true') return;
      final raw = m['org.do_no_stock_groups'] ?? 'all';
      var scope = 'all main groups';
      if (raw.startsWith('[')) {
        final l = (jsonDecode(raw) as List).map((e) => '$e').toList();
        scope = l.isEmpty ? '' : (l.length <= 3 ? l.join(', ') : '${l.length} main groups');
      }
      if (mounted) setState(() => _scope = scope);
    } catch (e) {
      if (mounted) setState(() => _err = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    _maybeReload(ref.watch(currentUserProvider));
    final scope = _scope;
    if (scope == null && _err != null) {
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text('Could not check the stock-guard setting: $_err',
            style: const TextStyle(fontSize: 11, color: Colors.grey)),
      );
    }
    if (scope == null) return const SizedBox.shrink();
    final none = scope.isEmpty;
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: const Color(0xFFFFF7ED),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: const Color(0xFFF59E0B)),
        ),
        child: Row(children: [
          const Icon(Icons.warning_amber_rounded, color: Color(0xFFD97706)),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              none
                  ? 'Stock guard setting is ON but no main group is selected, so Delivery Orders are still blocked without stock. '
                      'Pick the groups, or turn the setting off.'
                  : 'Safety guard is OFF: Delivery Orders can go out without stock ($scope). '
                      'Stock can go negative. Turn it off when you no longer need it.',
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Color(0xFF92400E)),
            ),
          ),
          const SizedBox(width: 10),
          TextButton(onPressed: () => context.go('/erp/admin-settings'), child: const Text('Review')),
        ]),
      ),
    );
  }
}
