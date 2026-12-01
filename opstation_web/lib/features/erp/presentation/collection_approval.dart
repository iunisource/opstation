import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';

/// Whether collections need approval, and what the signed-in user may do about it.
class CollectionApprovalState {
  final bool on, isApprover, sole, canManage;
  final int approverCount;
  final String me;
  const CollectionApprovalState({this.on = false, this.isApprover = false, this.sole = false, this.canManage = false, this.approverCount = 0, this.me = ''});

  /// An approver may approve their own entry only when they are the only approver.
  bool get canSelfApprove => isApprover && sole;

  static Future<CollectionApprovalState> load(String orgId) async {
    try {
      final r = await Supabase.instance.client.rpc('collection_approval_state', params: {'p_org': orgId});
      final m = Map<String, dynamic>.from(r as Map);
      return CollectionApprovalState(
        on: m['on'] == true, isApprover: m['is_approver'] == true, sole: m['sole_approver'] == true,
        canManage: m['can_manage'] == true, approverCount: (m['approver_count'] as num?)?.toInt() ?? 0, me: '${m['me'] ?? ''}',
      );
    } catch (_) {
      return const CollectionApprovalState(); // SQL not run yet: behaves as "approval off"
    }
  }
}

/// Approve or reject collections. items: [{source_type, source_id}].
Future<Map<String, dynamic>> decideCollections(String orgId, List<Map<String, String>> items, bool approve, {String? reason}) async {
  final r = await Supabase.instance.client.rpc('decide_collections', params: {
    'p_org': orgId, 'p_items': items, 'p_approve': approve, 'p_reason': reason,
  });
  return Map<String, dynamic>.from(r as Map);
}

/// Cancel an approval or a rejection: the collection goes back to "awaiting".
Future<Map<String, dynamic>> cancelDecisions(String orgId, List<Map<String, String>> items) async {
  final r = await Supabase.instance.client.rpc('cancel_collection_decisions', params: {'p_org': orgId, 'p_items': items});
  return Map<String, dynamic>.from(r as Map);
}

String decisionSummary(Map<String, dynamic> r, bool approve) {
  final done = (r['done'] as num?)?.toInt() ?? 0;
  final own = (r['skipped_own'] as num?)?.toInt() ?? 0;
  final onV = (r['skipped_on_voucher'] as num?)?.toInt() ?? 0;
  final parts = <String>[
    '$done ${approve ? 'approved' : 'rejected'}',
    if (own > 0) '$own of your own entries skipped (someone else must decide them)',
    if (onV > 0) '$onV already on a voucher',
  ];
  return parts.join(' · ');
}

/// Master admins pick who may approve collections, from the organisation's ERP users.
class CollectionApproversDialog extends StatefulWidget {
  final String orgId;
  const CollectionApproversDialog({super.key, required this.orgId});

  static Future<bool?> show(BuildContext context, String orgId) =>
      showDialog<bool>(context: context, builder: (_) => CollectionApproversDialog(orgId: orgId));

  @override
  State<CollectionApproversDialog> createState() => _CollectionApproversDialogState();
}

class _CollectionApproversDialogState extends State<CollectionApproversDialog> {
  List<Map<String, dynamic>> _users = [];
  final Set<String> _picked = {};
  bool _loading = true, _saving = false;
  String? _err;
  String _q = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final c = Supabase.instance.client;
      final u = await c.from('users').select('id, name, role').eq('org_id', widget.orgId)
          .inFilter('role', ['superAdmin', 'masterAdmin', 'admin', 'dispatchManager', 'accountant', 'erpUser']).order('name');
      final a = await c.from('collection_approvers').select('user_id').eq('org_id', widget.orgId);
      if (!mounted) return;
      setState(() {
        _users = List<Map<String, dynamic>>.from(u as List);
        _picked..clear()..addAll([for (final r in (a as List)) '${r['user_id']}']);
        _loading = false;
      });
    } catch (e) {
      if (mounted) setState(() { _err = friendlyError('Could not load users', e); _loading = false; });
    }
  }

  Future<void> _save() async {
    setState(() { _saving = true; _err = null; });
    try {
      await Supabase.instance.client.rpc('set_collection_approvers', params: {'p_org': widget.orgId, 'p_users': _picked.toList()});
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) setState(() { _saving = false; _err = friendlyError('Could not save the approvers', e); });
    }
  }

  String _role(String r) => const {
        'superAdmin': 'Super admin', 'masterAdmin': 'Master admin', 'admin': 'Admin',
        'dispatchManager': 'Dispatch manager', 'accountant': 'Accountant', 'erpUser': 'ERP user',
      }[r] ?? r;

  @override
  Widget build(BuildContext context) {
    final q = _q.trim().toLowerCase();
    final list = _users.where((u) => q.isEmpty || '${u['name']}'.toLowerCase().contains(q)).toList();
    return AlertDialog(
      title: const Text('Collection approvers', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
      content: SizedBox(
        width: 460,
        height: 420,
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('Any one of them can approve a collection. Nobody approves their own entry unless they are the only approver.',
                    style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
                const SizedBox(height: 10),
                TextField(
                  decoration: const InputDecoration(isDense: true, hintText: 'Search users…', prefixIcon: Icon(Icons.search, size: 18)),
                  onChanged: (v) => setState(() => _q = v),
                ),
                const SizedBox(height: 6),
                Expanded(
                  child: ListView(children: [
                    for (final u in list)
                      CheckboxListTile(
                        dense: true,
                        value: _picked.contains('${u['id']}'),
                        title: Text('${u['name']}', style: const TextStyle(fontSize: 13)),
                        subtitle: Text(_role('${u['role']}'), style: const TextStyle(fontSize: 11)),
                        onChanged: (v) => setState(() { if (v == true) { _picked.add('${u['id']}'); } else { _picked.remove('${u['id']}'); } }),
                      ),
                  ]),
                ),
                if (_err != null) Text(_err!, style: const TextStyle(color: Colors.red, fontSize: 12.5)),
              ]),
      ),
      actions: [
        TextButton(onPressed: _saving ? null : () => Navigator.of(context).pop(), child: const Text('Cancel')),
        ElevatedButton(
          style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary),
          onPressed: _saving || _loading ? null : _save,
          child: Text('Save (${_picked.length})'),
        ),
      ],
    );
  }
}
