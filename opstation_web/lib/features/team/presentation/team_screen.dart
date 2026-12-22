import 'package:flutter/material.dart';
import '../../../core/layout/main_layout.dart' show deviceChangePendingProvider;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/theme/app_theme.dart';
import '../../auth/auth_controller.dart';
import 'salesperson_history_screen.dart';
import 'driver_history_screen.dart';
import 'team_member_360_screen.dart';
import '../../../core/widgets/responsive.dart';
import 'package:opstation_web/core/users/user_status.dart';
import '../../erp/widgets/user_pin_dialog.dart';

class TeamScreen extends ConsumerStatefulWidget {
  /// Opens this member's route history once the list loads (push-notification
  /// deep link: /team?history=<user id>).
  final String? historyId;
  const TeamScreen({super.key, this.historyId});
  @override
  ConsumerState<TeamScreen> createState() => _TeamScreenState();
}

class _TeamScreenState extends ConsumerState<TeamScreen> {
  List<Map<String, dynamic>> _users = [];
  bool _loading = true;
  String _search = '';

  bool _showArchived = false;
  String? _roleFilter; // null = all user types

  // Storekeepers are bound to branches (counts they see + pushes they get).
  List<Map<String, dynamic>> _branches = [];
  Map<String, Set<String>> _skBranches = {}; // storekeeper user id -> branch ids

  Future<void> _loadBranches(String orgId, List<Map<String, dynamic>> users) async {
    try {
      final c = Supabase.instance.client;
      final br = await c.from('branches').select('id, name, is_virtual, is_active').eq('org_id', orgId).order('name');
      _branches = [
        for (final b in br as List)
          if (b['is_virtual'] != true && b['is_active'] != false) Map<String, dynamic>.from(b as Map)
      ];
      final sk = [for (final u in users) if (u['role'] == 'storekeeper') '${u['id']}'];
      final m = <String, Set<String>>{for (final id in sk) id: <String>{}};
      if (sk.isNotEmpty) {
        final rows = await c.from('erp_user_branches').select('user_id, branch_id').inFilter('user_id', sk);
        for (final r in rows as List) { m['${r['user_id']}']?.add('${r['branch_id']}'); }
        for (final u in users) {
          final old = u['branch_id'];
          if (u['role'] == 'storekeeper' && old != null && '$old'.isNotEmpty) m['${u['id']}']?.add('$old');
        }
      }
      if (mounted) setState(() => _skBranches = m);
    } catch (_) {}
  }

  /// Save a storekeeper's branches: the assignment table plus the single branch on the user.
  Future<void> _saveStorekeeperBranches(String orgId, String userId, Set<String> sel) async {
    final c = Supabase.instance.client;
    final ex = await c.from('erp_user_branches').select('branch_id').eq('user_id', userId);
    final have = {for (final r in ex as List) '${r['branch_id']}'};
    final add = sel.difference(have), drop = have.difference(sel);
    final stamp = DateTime.now().microsecondsSinceEpoch;
    var n = 0;
    if (add.isNotEmpty) {
      await c.from('erp_user_branches').insert([
        for (final b in add) {'id': 'eub_${stamp}_${n++}', 'org_id': orgId, 'user_id': userId, 'branch_id': b},
      ]);
    }
    if (drop.isNotEmpty) {
      await c.from('erp_user_branches').delete().eq('user_id', userId).inFilter('branch_id', drop.toList());
    }
    await c.from('users').update({'branch_id': sel.isEmpty ? null : sel.first}).eq('id', userId);
  }

  Widget _branchPicker(Set<String> sel, void Function(VoidCallback) setS, {bool required = false}) {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(required ? 'Branch *' : 'Branch', style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
      const SizedBox(height: 2),
      const Text('This storekeeper only sees stock counts of these branches and gets their notifications.',
          style: TextStyle(color: AppTheme.textSecondary, fontSize: 12)),
      const SizedBox(height: 6),
      if (_branches.isEmpty) const Text('No branches found.', style: TextStyle(color: AppTheme.textSecondary, fontSize: 12)),
      Wrap(spacing: 8, runSpacing: 6, children: [
        for (final b in _branches)
          FilterChip(
            label: Text('${b['name']}'),
            selected: sel.contains('${b['id']}'),
            onSelected: (v) => setS(() { if (v) { sel.add('${b['id']}'); } else { sel.remove('${b['id']}'); } }),
          ),
      ]),
    ]);
  }

  List<Map<String, dynamic>> get _filteredUsers {
    final q = _search.trim().toLowerCase();
    // Archived members are hidden unless "Show archived" is on.
    final base = _users.where((u) => isArchivedUser(u) == _showArchived &&
        (_roleFilter == null || (u['role'] as String? ?? '') == _roleFilter)).toList();
    if (q.isEmpty) return base;
    return base.where((u) {
      final hay = [
        u['name'], u['email'], u['role'], u['phone'],
      ].map((v) => (v as String? ?? '').toLowerCase()).join(' ');
      return hay.contains(q);
    }).toList();
  }

  String? _openedHistory;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant TeamScreen old) {
    super.didUpdateWidget(old);
    if (widget.historyId != old.historyId) {
      _openedHistory = null;
      _openFocus();
    }
  }

  void _openFocus() {
    final id = widget.historyId;
    if (id == null || id.isEmpty || id == _openedHistory || _loading) return;
    final hits = _users.where((x) => x['id'] == id).toList();
    if (hits.isEmpty) return;
    final u = hits.first;
    _openedHistory = id;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _openHistory(context, u);
    });
  }

  Future<void> _load() async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) return;
    try {
      final rows = await Supabase.instance.client
          .from('users')
          .select()
          .eq('org_id', orgId)
          .neq('role', 'retailer')
          .order('name');
      setState(() { _users = List<Map<String, dynamic>>.from(rows); _loading = false; });
      _loadBranches(orgId, _users);
      _openFocus();
    } catch (_) { setState(() => _loading = false); }
  }

  /// User-type filter beans: All + each type on the team, with counts.
  Widget _roleBeans() {
    final base = _users.where((u) => isArchivedUser(u) == _showArchived).toList();
    final counts = <String, int>{};
    for (final u in base) {
      final r = u['role'] as String? ?? '';
      if (r.isEmpty) continue;
      counts[r] = (counts[r] ?? 0) + 1;
    }
    const order = ['masterAdmin', 'admin', 'erpUser', 'accountant', 'dispatchManager', 'salesperson', 'surveyor', 'auditor', 'storekeeper', 'driver'];
    final roles = counts.keys.toList()
      ..sort((a, b) {
        final ia = order.indexOf(a), ib = order.indexOf(b);
        return (ia < 0 ? 99 : ia).compareTo(ib < 0 ? 99 : ib);
      });
    if (_roleFilter != null && !counts.containsKey(_roleFilter)) _roleFilter = null;
    Widget bean(String label, String? value, int n) {
      final on = _roleFilter == value;
      final c = value == null ? AppTheme.primary : _roleColor(value);
      return ChoiceChip(
        label: Text('$label ($n)', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600,
            color: on ? Colors.white : c)),
        selected: on,
        showCheckmark: false,
        selectedColor: c,
        backgroundColor: c.withOpacity(0.08),
        side: BorderSide(color: c.withOpacity(on ? 1 : 0.3)),
        shape: const StadiumBorder(),
        visualDensity: VisualDensity.compact,
        onSelected: (_) => setState(() => _roleFilter = value),
      );
    }
    return Wrap(spacing: 8, runSpacing: 8, children: [
      bean('All', null, base.length),
      for (final r in roles) bean(_roleLabel(r), r, counts[r]!),
    ]);
  }

  Color _roleColor(String role) {
    switch (role) {
      case 'masterAdmin': return AppTheme.primary;
      case 'admin': return const Color(0xFF8B5CF6);
      case 'salesperson': return AppTheme.success;
      case 'driver': return AppTheme.warning;
      case 'dispatchManager': return const Color(0xFF06B6D4);
      case 'surveyor': return const Color(0xFFEC4899);
      case 'auditor': return const Color(0xFFDB2777);
      case 'storekeeper': return const Color(0xFF0D9488);
      case 'accountant': return const Color(0xFF4F46E5);
      default: return AppTheme.textSecondary;
    }
  }

  String _roleLabel(String role) {
    switch (role) {
      case 'masterAdmin': return 'Master Admin';
      case 'admin': return 'Admin';
      case 'salesperson': return 'Salesperson';
      case 'driver': return 'Driver';
      case 'dispatchManager': return 'Dispatch Manager';
      case 'surveyor': return 'Surveyor';
      case 'auditor': return 'Auditor';
      case 'storekeeper': return 'Storekeeper';
      case 'accountant': return 'Accountant';
      case 'erpUser': return 'ERP User';
      case 'superAdmin': return 'Super Admin';
      default: return role;
    }
  }

  // ---- Authorization helpers ------------------------------------------
  //
  // Team is the single place to manage org members: create (through the
  // `create-team-user` edge function, which provisions the real Supabase
  // Auth login), edit, reset password, deactivate, delete (masterAdmin
  // only) and assign routes. Creation used to live on mobile, but that
  // path never created an auth credential — the web function does.

  /// Roles the viewer may assign when creating or re-roling a member.
  /// Mirrors the mobile `assignableRolesFor` hierarchy and the server-side
  /// check in `create-team-user`: admins may only manage field roles;
  /// masterAdmins may also make admins; superAdmins may also make masters.
  List<String> _assignableRoles(String? viewerRole) {
    const field = ['salesperson', 'driver', 'surveyor', 'auditor', 'storekeeper', 'dispatchManager', 'accountant'];
    switch (viewerRole) {
      case 'superAdmin':
        return ['masterAdmin', 'admin', ...field];
      case 'masterAdmin':
        return ['admin', ...field];
      case 'admin':
        return field;
      default:
        return const [];
    }
  }

  bool _canEdit(String? viewerRole, Map<String, dynamic> target, String? viewerId) {
    final targetRole = target['role'] as String? ?? '';
    final isSelf = viewerId != null && target['id'] == viewerId;
    if (viewerRole == 'masterAdmin') return true;
    if (viewerRole == 'admin') {
      if (isSelf) return true;
      if (targetRole == 'masterAdmin' || targetRole == 'admin') return false;
      return true;
    }
    return false;
  }

  bool _canDeactivate(String? viewerRole, Map<String, dynamic> target, String? viewerId) {
    final targetRole = target['role'] as String? ?? '';
    final isSelf = viewerId != null && target['id'] == viewerId;
    if (isSelf) return false;
    if (viewerRole == 'masterAdmin') return true;
    if (viewerRole == 'admin') {
      if (targetRole == 'masterAdmin' || targetRole == 'admin') return false;
      return true;
    }
    return false;
  }

  bool _canDelete(String? viewerRole, Map<String, dynamic> target, String? viewerId) {
    final isSelf = viewerId != null && target['id'] == viewerId;
    if (isSelf) return false;
    if (viewerRole == 'masterAdmin') return true;
    return false;
  }

  void _openHistory(BuildContext context, Map<String, dynamic> u) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => SalespersonHistoryScreen(
        userId: u['id'] as String,
        userName: u['name'] as String? ?? '',
      ),
    ));
  }

  void _openDriverHistory(BuildContext context, Map<String, dynamic> u) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => DriverHistoryScreen(
        userId: u['id'] as String,
        userName: u['name'] as String? ?? '',
      ),
    ));
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating),
    );
  }

  @override
  Widget build(BuildContext context) {
    final viewer = ref.watch(authControllerProvider).valueOrNull;
    final viewerRole = viewer?.role.name;
    final viewerId = viewer?.id;

    return Container(
      color: AppTheme.background,
      padding: EdgeInsets.all(MediaQuery.of(context).size.width < 700 ? 16 : 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            const Text('Team', style: TextStyle(fontSize: 28, fontWeight: FontWeight.w800)),
            const Spacer(),
            if (_assignableRoles(viewerRole).isNotEmpty)
              ElevatedButton.icon(
                onPressed: () => _showCreateMember(context, viewerRole),
                icon: const Icon(Icons.person_add_alt_1, size: 18),
                label: const Text('Add Member'),
              ),
          ]),
          const SizedBox(height: 8),
          Row(children: [
            Text(
                _showArchived
                    ? '${_filteredUsers.length} archived'
                    : '${_filteredUsers.length} of ${_users.where((u) => !isArchivedUser(u)).length} members',
                style: const TextStyle(color: AppTheme.textSecondary)),
            const SizedBox(width: 12),
            FilterChip(
              label: Text(_showArchived
                  ? 'Showing archived'
                  : 'Show archived (${_users.where(isArchivedUser).length})'),
              selected: _showArchived,
              onSelected: (v) => setState(() => _showArchived = v),
              avatar: Icon(_showArchived ? Icons.inventory_2 : Icons.inventory_2_outlined, size: 16),
            ),
          ]),
          const SizedBox(height: 16),
          TextField(
            decoration: const InputDecoration(
              hintText: 'Search by name, email, role or phone…',
              prefixIcon: Icon(Icons.search),
              isDense: true,
            ),
            onChanged: (v) => setState(() => _search = v),
          ),
          const SizedBox(height: 10),
          _roleBeans(),
          const SizedBox(height: 12),
          if (_loading)
            const Center(child: CircularProgressIndicator())
          else
            Expanded(
              child: HScrollOnNarrow(minWidth: 1000, child: Container(
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: AppTheme.border),
                ),
                child: Column(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                      decoration: const BoxDecoration(
                        color: AppTheme.background,
                        borderRadius: BorderRadius.vertical(top: Radius.circular(12)),
                      ),
                      child: const Row(children: [
                        Expanded(flex: 3, child: Text('Name', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
                        Expanded(flex: 3, child: Text('Email', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
                        Expanded(flex: 2, child: Text('Role', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
                        Expanded(flex: 2, child: Text('Phone', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
                        Expanded(flex: 1, child: Text('Status', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppTheme.textSecondary))),
                        SizedBox(width: 340),
                      ]),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: Builder(builder: (_) {
                        final list = _filteredUsers;
                        return ListView.separated(
                        itemCount: list.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (_, i) {
                          final u = list[i];
                          final role = u['role'] as String? ?? '';
                          final isActive = u['is_active'] as bool? ?? true;
                          final canEdit = _canEdit(viewerRole, u, viewerId);
                          final canDeactivate = _canDeactivate(viewerRole, u, viewerId);
                          final canDelete = _canDelete(viewerRole, u, viewerId);
                          return Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                            child: Row(children: [
                              Expanded(flex: 3, child: Row(children: [
                                CircleAvatar(
                                  radius: 18,
                                  backgroundColor: _roleColor(role).withOpacity(0.1),
                                  child: Text((u['name'] as String? ?? 'U').substring(0, 1).toUpperCase(),
                                    style: TextStyle(color: _roleColor(role), fontWeight: FontWeight.w700)),
                                ),
                                const SizedBox(width: 10),
                                Flexible(child: Text(u['name'] as String? ?? '', style: const TextStyle(fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis)),
                                if (role == 'storekeeper' && (_skBranches['${u['id']}']?.isEmpty ?? true)) ...[
                                  const SizedBox(width: 8),
                                  Tooltip(
                                    message: 'No branch set: this storekeeper sees the counts of every branch. Open Edit to set one.',
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                      decoration: BoxDecoration(color: const Color(0xFFFEF3C7), borderRadius: BorderRadius.circular(10)),
                                      child: const Row(mainAxisSize: MainAxisSize.min, children: [
                                        Icon(Icons.warning_amber_rounded, size: 12, color: Color(0xFF92400E)),
                                        SizedBox(width: 3),
                                        Text('No branch', style: TextStyle(color: Color(0xFF92400E), fontSize: 11, fontWeight: FontWeight.w700)),
                                      ]),
                                    ),
                                  ),
                                ],
                                if ((ref.watch(deviceChangePendingProvider).valueOrNull?[u['id']] ?? 0) > 0) ...[
                                  const SizedBox(width: 8),
                                  Tooltip(
                                    message: 'Phone change waiting — open the profile → Devices',
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                      decoration: BoxDecoration(color: AppTheme.danger, borderRadius: BorderRadius.circular(10)),
                                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                                        const Icon(Icons.smartphone, size: 12, color: Colors.white),
                                        const SizedBox(width: 3),
                                        Text('${ref.watch(deviceChangePendingProvider).valueOrNull?[u['id']] ?? 0}',
                                            style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w800)),
                                      ]),
                                    ),
                                  ),
                                ],
                              ])),
                              Expanded(flex: 3, child: Text(u['email'] as String? ?? '', style: const TextStyle(color: AppTheme.textSecondary, fontSize: 13))),
                              Expanded(flex: 2, child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                decoration: BoxDecoration(color: _roleColor(role).withOpacity(0.1), borderRadius: BorderRadius.circular(6)),
                                child: Text(_roleLabel(role), style: TextStyle(color: _roleColor(role), fontSize: 12, fontWeight: FontWeight.w600)),
                              )),
                              Expanded(flex: 2, child: Text(u['phone'] as String? ?? '-', style: const TextStyle(fontSize: 13))),
                              Expanded(flex: 1, child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                decoration: BoxDecoration(
                                  color: isActive ? AppTheme.success.withOpacity(0.1) : AppTheme.danger.withOpacity(0.1),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(isActive ? 'Active' : 'Inactive',
                                  style: TextStyle(color: isActive ? AppTheme.success : AppTheme.danger, fontSize: 12, fontWeight: FontWeight.w600)),
                              )),
                              SizedBox(width: 340, child: SingleChildScrollView(scrollDirection: Axis.horizontal, reverse: true, child: Row(mainAxisSize: MainAxisSize.min, children: [
                                IconButton(
                                  icon: const Icon(Icons.account_circle_outlined, size: 18, color: AppTheme.primary),
                                  onPressed: () async {
                                    await Navigator.of(context).push(MaterialPageRoute(
                                      builder: (_) => TeamMember360Screen(user: u),
                                    ));
                                    ref.invalidate(deviceChangePendingProvider);
                                  },
                                  tooltip: 'Profile',
                                ),
                                if (canEdit)
                                  IconButton(icon: const Icon(Icons.edit_outlined, size: 18), onPressed: () => _showEditUser(context, u, viewerRole), tooltip: 'Edit'),
                                if (canEdit)
                                  IconButton(icon: const Icon(Icons.lock_reset, size: 18), onPressed: () => _resetPassword(u), tooltip: 'Reset password'),
                                if (canEdit && !kNoPinRoles.contains(role))
                                  IconButton(
                                    icon: const Icon(Icons.pin_outlined, size: 18),
                                    tooltip: 'App PIN',
                                    onPressed: () => showUserPinDialog(context, userId: '${u['id']}', userName: '${u['name'] ?? ''}', orgId: '${u['org_id']}'),
                                  ),
                                if (role == 'salesperson') ...[
                                  IconButton(
                                    icon: const Icon(Icons.history, size: 18, color: AppTheme.success),
                                    onPressed: () => _openHistory(context, u),
                                    tooltip: 'Visit History',
                                  ),
                                  IconButton(
                                    icon: const Icon(Icons.alt_route, size: 18, color: AppTheme.primary),
                                    onPressed: () => _showAssignRoutes(context, u),
                                    tooltip: 'Assign Routes',
                                  ),
                                ],
                                if (role == 'driver')
                                  IconButton(
                                    icon: const Icon(Icons.history, size: 18, color: AppTheme.success),
                                    onPressed: () => _openDriverHistory(context, u),
                                    tooltip: 'Delivery History',
                                  ),
                                if ((role == 'erpUser' || role == 'storekeeper') && (viewerRole == 'admin' || viewerRole == 'masterAdmin'))
                                  IconButton(
                                    icon: const Icon(Icons.admin_panel_settings_outlined, size: 18, color: AppTheme.primary),
                                    onPressed: () => context.go('/erp/users?edit=${Uri.encodeComponent('${u['id']}')}'),
                                    tooltip: 'Go to permissions',
                                  ),
                                if (canDeactivate)
                                  IconButton(
                                    icon: Icon(isActive ? Icons.block : Icons.check_circle_outline, size: 18,
                                      color: isActive ? AppTheme.danger : AppTheme.success),
                                    onPressed: () => _toggleActive(u),
                                    tooltip: isActive ? 'Deactivate' : 'Activate',
                                  ),
                                // Only deactivated members can be archived.
                                if (canDeactivate && (!isActive || isArchivedUser(u)))
                                  IconButton(
                                    icon: Icon(isArchivedUser(u) ? Icons.unarchive_outlined : Icons.archive_outlined,
                                        size: 18, color: AppTheme.textSecondary),
                                    onPressed: () => _toggleArchived(u),
                                    tooltip: isArchivedUser(u) ? 'Unarchive' : 'Archive',
                                  ),
                                if (canDelete)
                                  IconButton(
                                    icon: const Icon(Icons.delete_outline, size: 18, color: AppTheme.danger),
                                    onPressed: () => _delete(u),
                                    tooltip: 'Delete',
                                  ),
                              ]))),
                            ]),
                          );
                        },
                        );
                      }),
                    ),
                  ],
                ),
              )),
            ),
        ],
      ),
    );
  }

  Future<void> _toggleActive(Map<String, dynamic> u) async {
    final viewer = ref.read(authControllerProvider).valueOrNull;
    if (viewer != null && u['id'] == viewer.id) {
      _showSnack("You can't deactivate yourself.");
      return;
    }
    final newVal = !(u['is_active'] as bool? ?? true);
    final err = await setUserActive(u['id'] as String, newVal);
    if (err != null) {
      _showSnack('Failed: $err');
      return;
    }
    _showSnack(newVal ? 'User activated' : 'User deactivated');
    _load();
  }

  Future<void> _toggleArchived(Map<String, dynamic> u) async {
    final viewer = ref.read(authControllerProvider).valueOrNull;
    if (viewer != null && u['id'] == viewer.id) {
      _showSnack("You can't archive yourself.");
      return;
    }
    final archive = !isArchivedUser(u);
    if (archive && (u['is_active'] as bool? ?? true)) {
      _showSnack('Deactivate the member first — only deactivated members can be archived.');
      return;
    }
    if (archive) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (dlg) => AlertDialog(
          title: Text('Archive ${u['name'] ?? 'member'}?'),
          content: const Text(
              'They are hidden from the team list (they stay deactivated). '
              'Their visits, orders and history stay. Find them under "Show archived" to restore.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dlg, false), child: const Text('Cancel')),
            ElevatedButton(onPressed: () => Navigator.pop(dlg, true), child: const Text('Archive')),
          ],
        ),
      );
      if (ok != true) return;
    }
    final err = await setUserArchived(u['id'] as String, archive);
    if (err != null) {
      _showSnack(err);
      return;
    }
    _showSnack(archive ? 'Member archived' : 'Member unarchived — still inactive until you activate them');
    _load();
  }

  Future<void> _delete(Map<String, dynamic> u) async {
    final viewer = ref.read(authControllerProvider).valueOrNull;
    if (viewer != null && u['id'] == viewer.id) {
      _showSnack("You can't delete yourself.");
      return;
    }
    final confirm = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Delete User'),
        content: Text('Permanently delete ${u['name']}? This cannot be undone.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context, rootNavigator: true).pop(false), child: const Text('Cancel')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.danger),
            onPressed: () => Navigator.of(context, rootNavigator: true).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirm != true) return;
    try {
      await Supabase.instance.client.from('users').delete().eq('id', u['id']);
      _showSnack('User deleted');
      _load();
    } catch (e) {
      _showSnack('Failed: ${e.toString().split('\n').first}');
    }
  }

  /// Enforce the org's max_users cap (same rule the superadmin flow uses).
  /// Returns true when another member may be added. Never blocks on a read
  /// failure — the edge function is the final gate anyway.
  Future<bool> _withinUserLimit(String orgId) async {
    try {
      final client = Supabase.instance.client;
      final org = await client.from('orgs').select('max_users').eq('id', orgId).maybeSingle();
      final max = (org?['max_users'] as num?)?.toInt();
      if (max == null || max <= 0) return true;
      final rows = await client.from('users').select('id').eq('org_id', orgId).or('role.is.null,role.neq.retailer');
      return (rows as List).length < max;
    } catch (_) {
      return true;
    }
  }

  String? _friendlyError(dynamic code) {
    switch (code) {
      case 'email_exists': return 'That email is already in use.';
      case 'weak_password': return 'Password must be at least 6 characters.';
      case 'forbidden':
      case 'forbidden_role': return 'You do not have permission to create this member.';
      case 'missing_fields': return 'Please fill in all required fields.';
      case null: return null;
      default: return code.toString();
    }
  }

  /// Create a member. Provisions the real Supabase Auth login via the
  /// `create-team-user` edge function (which also writes the users row),
  /// so the person can sign in on mobile or web straight away. They are
  /// forced to set a new password on first login.
  Future<void> _showCreateMember(BuildContext context, String? viewerRole) async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) { _showSnack('Not authenticated'); return; }
    final roles = _assignableRoles(viewerRole);
    if (roles.isEmpty) return;

    final nameCtrl = TextEditingController();
    final emailCtrl = TextEditingController();
    final phoneCtrl = TextEditingController();
    final passCtrl = TextEditingController();
    String role = roles.contains('salesperson') ? 'salesperson' : roles.first;
    final Set<String> selBranches = {};

    await showDialog(
      context: context,
      builder: (_) => StatefulBuilder(builder: (ctx, setS) => AlertDialog(
        title: const Text('Add Member'),
        content: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              TextField(controller: nameCtrl, decoration: const InputDecoration(labelText: 'Full Name *')),
              const SizedBox(height: 12),
              TextField(
                controller: emailCtrl,
                keyboardType: TextInputType.emailAddress,
                decoration: const InputDecoration(labelText: 'Email *', helperText: 'Used to log in on the app'),
              ),
              const SizedBox(height: 12),
              TextField(controller: phoneCtrl, keyboardType: TextInputType.phone,
                  decoration: const InputDecoration(labelText: 'Phone')),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                value: role,
                decoration: const InputDecoration(labelText: 'Role *'),
                items: roles.map((r) => DropdownMenuItem(value: r, child: Text(_roleLabel(r)))).toList(),
                onChanged: (v) => setS(() => role = v ?? role),
              ),
              if (role == 'storekeeper') ...[
                const SizedBox(height: 12),
                Align(alignment: Alignment.centerLeft, child: _branchPicker(selBranches, setS, required: true)),
              ],
              const SizedBox(height: 12),
              TextField(
                controller: passCtrl,
                decoration: const InputDecoration(
                  labelText: 'Starting password *',
                  helperText: 'At least 6 characters. They must change it at first login.',
                ),
              ),
            ]),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(), child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () async {
              final name = nameCtrl.text.trim();
              final email = emailCtrl.text.trim().toLowerCase();
              if (name.isEmpty) { _showSnack('Name is required'); return; }
              if (email.isEmpty || !email.contains('@')) { _showSnack('A valid email is required'); return; }
              if (passCtrl.text.length < 6) { _showSnack('Password must be at least 6 characters'); return; }
              if (role == 'storekeeper' && selBranches.isEmpty) { _showSnack('Pick the branch this storekeeper works in'); return; }
              if (!await _withinUserLimit(orgId)) {
                _showSnack('User limit reached for this organization. Deactivate someone or contact your administrator.');
                return;
              }
              try {
                final res = await Supabase.instance.client.functions.invoke('create-team-user', body: {
                  'name': name,
                  'email': email,
                  'phone': phoneCtrl.text.trim(),
                  'password': passCtrl.text,
                  'role': role,
                  'orgId': orgId,
                });
                final data = res.data as Map<String, dynamic>?;
                if (data == null || data['userId'] == null) {
                  throw Exception(_friendlyError(data?['error']) ?? 'Failed to create member');
                }
                var branchNote = '';
                if (role == 'storekeeper') {
                  try {
                    await _saveStorekeeperBranches(orgId, '${data['userId']}', selBranches);
                  } catch (_) {
                    branchNote = ' (branch not saved: set it from Edit)';
                  }
                }
                if (ctx.mounted) Navigator.of(ctx, rootNavigator: true).pop();
                _showSnack('Member added$branchNote');
                _load();
              } on FunctionException catch (e) {
                // invoke() throws on any non-2xx; the body carries our error code.
                final code = (e.details is Map) ? (e.details as Map)['error'] : null;
                _showSnack(_friendlyError(code) ?? 'Failed (${e.status})');
              } catch (e) {
                _showSnack('Failed: ${e.toString().split('\n').first}');
              }
            },
            child: const Text('Add'),
          ),
        ],
      )),
    );
  }

  /// Reset a member's password through the admin-API edge function so it
  /// lands in auth.users (the login source of truth for web and mobile).
  Future<void> _resetPassword(Map<String, dynamic> u) async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Reset password — ${u['name'] ?? ''}'),
        content: SizedBox(
          width: 380,
          child: TextField(controller: ctrl,
              decoration: const InputDecoration(labelText: 'New password', hintText: 'At least 6 characters')),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(true), child: const Text('Reset')),
        ],
      ),
    );
    if (ok != true) return;
    if (ctrl.text.length < 6) { _showSnack('Password must be at least 6 characters'); return; }
    try {
      final rp = await Supabase.instance.client.functions.invoke('reset-team-user-password',
          body: {'email': u['email'], 'newPassword': ctrl.text});
      final rd = rp.data as Map<String, dynamic>?;
      if (rd == null || rd['ok'] != true) throw Exception(rd?['error'] ?? 'Password reset failed');
      _showSnack('Password reset');
    } on FunctionException catch (e) {
      final code = (e.details is Map) ? (e.details as Map)['error'] : null;
      _showSnack(_friendlyError(code) ?? 'Password reset failed (${e.status})');
    } catch (e) {
      _showSnack('Failed: ${e.toString().split('\n').first}');
    }
  }

  void _showEditUser(BuildContext context, Map<String, dynamic> user, String? viewerRole) {
    final nameCtrl = TextEditingController(text: user['name'] ?? '');
    final phoneCtrl = TextEditingController(text: user['phone'] ?? '');
    String role = user['role'] ?? 'salesperson';
    final Set<String> selBranches = {...(_skBranches['${user['id']}'] ?? <String>{})};
    final orgIdForEdit = ref.read(currentUserProvider)?.orgId;
    // Only offer roles the viewer may assign, but always keep the member's
    // current role selectable so the dropdown value stays valid.
    final roleOptions = <String>{..._assignableRoles(viewerRole), role}.toList();

    showDialog(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('Edit Member'),
          content: SizedBox(
            width: 400,
            child: SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                TextField(controller: nameCtrl, decoration: const InputDecoration(labelText: 'Full Name')),
                const SizedBox(height: 12),
                // Email is the auth identity — not editable here. To change
                // someone's email, add them again with the new email and
                // delete the old row.
                TextField(
                  controller: TextEditingController(text: user['email'] ?? ''),
                  decoration: const InputDecoration(
                    labelText: 'Email (locked)',
                    helperText: 'Email is the auth identity and cannot be changed here.',
                  ),
                  enabled: false,
                ),
                const SizedBox(height: 12),
                TextField(controller: phoneCtrl, decoration: const InputDecoration(labelText: 'Phone')),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  value: role,
                  decoration: const InputDecoration(labelText: 'Role'),
                  items: roleOptions
                      .map((r) => DropdownMenuItem(value: r, child: Text(_roleLabel(r))))
                      .toList(),
                  onChanged: (v) => setS(() => role = v!),
                ),
                if (role == 'storekeeper') ...[
                  const SizedBox(height: 12),
                  Align(alignment: Alignment.centerLeft, child: _branchPicker(selBranches, setS)),
                ],
              ]),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(), child: const Text('Cancel')),
            ElevatedButton(
              onPressed: () async {
                if (nameCtrl.text.trim().isEmpty) {
                  ScaffoldMessenger.of(ctx).showSnackBar(
                    const SnackBar(content: Text('Name is required')));
                  return;
                }
                try {
                  await Supabase.instance.client.from('users').update({
                    'name': nameCtrl.text.trim(),
                    'phone': phoneCtrl.text.trim(),
                    'role': role,
                  }).eq('id', user['id']);
                  if (role == 'storekeeper' && orgIdForEdit != null) {
                    await _saveStorekeeperBranches(orgIdForEdit, '${user['id']}', selBranches);
                  }
                  if (ctx.mounted) Navigator.of(ctx, rootNavigator: true).pop();
                  _showSnack('Member updated');
                  _load();
                } catch (e) {
                  if (ctx.mounted) {
                    ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(
                      content: Text('Failed: ${e.toString().split('\n').first}'),
                    ));
                  }
                }
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showAssignRoutes(
      BuildContext context, Map<String, dynamic> user) async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    final actorId = ref.read(currentUserProvider)?.id;
    if (orgId == null || actorId == null) return;

    final client = Supabase.instance.client;
    List<Map<String, dynamic>> routes = [];
    Set<String> originalAssignedIds = {};
    // route_id -> (user_id, name) of whoever holds it now (if not this user).
    final ownerElsewhere = <String, (String, String)>{};

    try {
      final routesRes = await client
          .from('sales_routes')
          .select('id, name, kind, is_active')
          .eq('org_id', orgId)
          .order('name');
      final assignmentsRes = await client
          .from('route_assignments')
          .select('route_id')
          .eq('user_id', user['id']);
      // One route -> one owner at a time. Routes held by someone else are
      // still listed ("With …"): ticking one HANDS IT OVER to this person
      // (cover for an absent colleague); the database moves it in one step
      // and logs the hand-over (SQL 359).
      final allAssignmentsRes = await client
          .from('route_assignments')
          .select('user_id, route_id');
      final namesRes = await client.from('users').select('id, name').eq('org_id', orgId);
      final nameById = {
        for (final u in (namesRes as List)) (u as Map)['id'] as String: '${u['name'] ?? ''}',
      };
      for (final a in (allAssignmentsRes as List)) {
        final m = a as Map;
        final uid = m['user_id'] as String;
        final rid = m['route_id'] as String;
        if (uid != user['id']) ownerElsewhere[rid] = (uid, nameById[uid] ?? 'someone else');
      }
      routes = List<Map<String, dynamic>>.from(routesRes);
      originalAssignedIds = {
        for (final a in (assignmentsRes as List))
          (a as Map)['route_id'] as String,
      };
    } catch (e) {
      _showSnack('Failed to load: ${e.toString().split('\n').first}');
      return;
    }

    if (!context.mounted) return;

    final selectedIds = Set<String>.from(originalAssignedIds);
    final searchCtrl = TextEditingController();
    var assignedOnly = false;

    showDialog(
      context: context,
      builder: (_) => StatefulBuilder(builder: (ctx, setS) {
        final q = searchCtrl.text.trim().toLowerCase();
        // "Assigned only": the routes ticked for this person right now.
        final pool = assignedOnly
            ? routes.where((r) => selectedIds.contains(r['id'] as String)).toList()
            : routes;
        final visibleRoutes = q.isEmpty
            ? pool
            : pool.where((r) {
                final name = (r['name'] as String? ?? '').toLowerCase();
                return name.contains(q);
              }).toList();

        return AlertDialog(
          title: Text('Assign Routes — ${user['name'] ?? 'Salesperson'}'),
          content: SizedBox(
            width: 520,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              TextField(
                controller: searchCtrl,
                onChanged: (_) => setS(() {}),
                decoration: const InputDecoration(
                  hintText: 'Search routes by name...',
                  prefixIcon: Icon(Icons.search, size: 18),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 12),
              Row(children: [
                Expanded(
                  child: Text('${selectedIds.length} of ${routes.length} selected · routes "With …" belong to someone else — ticking one hands it over',
                      style: const TextStyle(
                          fontSize: 12, color: AppTheme.textSecondary)),
                ),
                const SizedBox(width: 8),
                FilterChip(
                  label: Text(assignedOnly ? 'Assigned only (${selectedIds.length})' : 'Show assigned only',
                      style: const TextStyle(fontSize: 12)),
                  selected: assignedOnly,
                  showCheckmark: true,
                  visualDensity: VisualDensity.compact,
                  onSelected: (v) => setS(() => assignedOnly = v),
                ),
              ]),
              const SizedBox(height: 8),
              Container(
                height: 320,
                decoration: BoxDecoration(
                    border: Border.all(color: AppTheme.border),
                    borderRadius: BorderRadius.circular(8)),
                child: visibleRoutes.isEmpty
                    ? Center(
                        child: Text(assignedOnly && selectedIds.isEmpty
                            ? 'No routes assigned yet.'
                            : 'No routes match your search.',
                            style: TextStyle(
                                color: AppTheme.textSecondary,
                                fontStyle: FontStyle.italic)))
                    : ListView(
                        children: visibleRoutes.map((r) {
                        final id = r['id'] as String;
                        final selected = selectedIds.contains(id);
                        final kind = r['kind'] as String? ?? 'recurring';
                        final isActive = r['is_active'] as bool? ?? true;
                        final other = ownerElsewhere[id];
                        final takingOver = other != null && selected;
                        return CheckboxListTile(
                          dense: true,
                          title: Text(r['name'] as String? ?? '',
                              style: const TextStyle(
                                  fontSize: 13, fontWeight: FontWeight.w600)),
                          subtitle: Text(
                              '${kind == 'recurring' ? 'Recurring' : 'One-time'}${isActive ? '' : ' · Inactive'}'
                              '${other == null ? '' : takingOver ? ' · will move from ${other.$2}' : ' · With ${other.$2}'}',
                              style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: takingOver ? FontWeight.w700 : FontWeight.w400,
                                  color: takingOver
                                      ? Colors.orange.shade800
                                      : AppTheme.textSecondary)),
                          value: selected,
                          onChanged: (v) => setS(() {
                            if (v == true) {
                              selectedIds.add(id);
                            } else {
                              selectedIds.remove(id);
                            }
                          }),
                        );
                      }).toList()),
              ),
            ]),
          ),
          actions: [
            TextButton(
                onPressed: () =>
                    Navigator.of(ctx, rootNavigator: true).pop(),
                child: const Text('Cancel')),
            ElevatedButton(
                onPressed: () async {
                  final toRemove =
                      originalAssignedIds.difference(selectedIds);
                  final toAdd =
                      selectedIds.difference(originalAssignedIds);

                  if (toRemove.isEmpty && toAdd.isEmpty) {
                    ScaffoldMessenger.of(ctx).showSnackBar(
                        const SnackBar(content: Text('No changes.')));
                    return;
                  }
                  // Hand-overs: confirm before taking routes from colleagues.
                  final takeovers = [
                    for (final id in toAdd)
                      if (ownerElsewhere[id] != null) id,
                  ];
                  if (takeovers.isNotEmpty) {
                    final nameOf = {for (final r in routes) r['id'] as String: '${r['name'] ?? ''}'};
                    final ok = await showDialog<bool>(
                      context: ctx,
                      builder: (dctx) => AlertDialog(
                        title: const Text('Hand over routes?'),
                        content: Text([
                          for (final id in takeovers)
                            '• ${nameOf[id]} — from ${ownerElsewhere[id]!.$2} to ${user['name'] ?? 'this person'}',
                        ].join('\n') +
                            '\n\nA route has one owner at a time; the previous owner loses it.'),
                        actions: [
                          TextButton(onPressed: () => Navigator.pop(dctx, false), child: const Text('Cancel')),
                          ElevatedButton(onPressed: () => Navigator.pop(dctx, true), child: const Text('Hand over')),
                        ],
                      ),
                    );
                    if (ok != true) return;
                  }

                  try {
                    for (final routeId in toRemove) {
                      await client
                          .from('route_assignments')
                          .delete()
                          .eq('user_id', user['id'])
                          .eq('route_id', routeId);
                    }
                    if (toAdd.isNotEmpty) {
                      final now = DateTime.now().toUtc().toIso8601String();
                      final newRows = [
                        for (final routeId in toAdd)
                          {
                            'user_id': user['id'],
                            'route_id': routeId,
                            'assigned_at': now,
                            'assigned_by': actorId,
                          }
                      ];
                      await client
                          .from('route_assignments')
                          .insert(newRows);

                      // FCM notify the salesperson about newly added routes.
                      try {
                        final routesById = {
                          for (final r in routes) r['id'] as String: r,
                        };
                        final names = [
                          for (final id in toAdd)
                            (routesById[id]?['name'] as String?) ?? 'a route',
                        ];
                        final body = names.length == 1
                            ? '${names.first} has been assigned to you.'
                            : '${names.length} new routes have been assigned: '
                                '${names.take(3).join(", ")}'
                                '${names.length > 3 ? "..." : ""}';
                        print('FCM: invoking send-notification for salesperson ${user['id']}');
                        await client.functions.invoke(
                          'send-notification',
                          body: {
                            'userId': user['id'],
                            'title': 'New Route Assigned',
                            'body': body,
                          },
                        );
                      } catch (e, st) {
                        print('FCM notify failed (web route assignment): $e\n$st');
                      }
                      // Tell each previous owner their route moved.
                      for (final id in toAdd) {
                        final prev = ownerElsewhere[id];
                        if (prev == null) continue;
                        try {
                          final rn = routes.firstWhere((r) => r['id'] == id,
                              orElse: () => <String, dynamic>{})['name'];
                          await client.functions.invoke('send-notification', body: {
                            'userId': prev.$1,
                            'title': 'Route handed over',
                            'body': '${rn ?? 'A route'} is now with ${user['name'] ?? 'a colleague'}.',
                          });
                        } catch (_) {}
                      }
                    }

                    if (ctx.mounted) {
                      Navigator.of(ctx, rootNavigator: true).pop();
                    }
                    _showSnack('Updated assignments: +${toAdd.length}, -${toRemove.length}');
                  } catch (e) {
                    if (ctx.mounted) {
                      ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(
                          content: Text(
                              'Failed: ${e.toString().split('\n').first}')));
                    }
                  }
                },
                child: const Text('Save')),
          ],
        );
      }),
    );
  }
}
