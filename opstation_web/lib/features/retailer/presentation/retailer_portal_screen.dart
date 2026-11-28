// ignore_for_file: avoid_web_libraries_in_flutter
import 'dart:html' as html;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:intl/intl.dart';
import 'package:flutter_map/flutter_map.dart';
import '../../../core/widgets/map_tiles.dart';
import 'package:latlong2/latlong.dart';
import '../../auth/retailer_auth_controller.dart';
import '../../erp/services/voucher_pdf.dart';
import '../../../core/notifications/push_service.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/format/money.dart';
import 'retailer_web_order_flow.dart';
import '../../../core/format/time_format.dart';
import '../../../core/widgets/brand_logo.dart';
import '../../../core/widgets/erp_pill.dart';

/// Badge counters shared between the tabs (which load the data) and the shell
/// (which paints the badges). Set by the tabs on load / mutation.
final _unreadUpdatesProvider = StateProvider<int>((_) => 0);
final _openComplaintsProvider = StateProvider<int>((_) => 0);

/// The retailer portal (web). A self-contained shell — NOT inside the staff
/// MainLayout. Tabs read/write only through the retailer_* SECURITY DEFINER
/// RPCs (+ the retailer-file-url Edge Function for private-bucket viewing).
/// Lives at /r.
class RetailerPortalScreen extends ConsumerStatefulWidget {
  const RetailerPortalScreen({super.key});
  @override
  ConsumerState<RetailerPortalScreen> createState() =>
      _RetailerPortalScreenState();
}

class _RetailerPortalScreenState extends ConsumerState<RetailerPortalScreen> {
  int _tab = 0;
  bool _promptedPwd = false;
  // Whether this retailer may see their account ledger (admin toggle). Loaded
  // once on open; the Ledger tab is appended only when true.
  bool _ledgerEnabled = false;
  String? _orgName; // supplier org this shop buys from
  // Browser push (order decisions, supplier updates, complaint replies).
  bool _pushChecked = false;
  bool _pushOn = false;
  bool _pushBusy = false;
  bool _pushDismissed = false;

  static const _baseTabs = [
    (icon: Icons.home_outlined, label: 'Home'),
    (icon: Icons.shopping_bag_outlined, label: 'My orders'),
    (icon: Icons.notifications_outlined, label: 'Updates'),
    (icon: Icons.folder_outlined, label: 'Files'),
    (icon: Icons.receipt_long_outlined, label: 'Invoices'),
    (icon: Icons.report_problem_outlined, label: 'Complaints'),
    (icon: Icons.location_on_outlined, label: 'Location'),
  ];

  List<({IconData icon, String label})> get _tabs => [
        ..._baseTabs,
        if (_ledgerEnabled)
          (icon: Icons.account_balance_wallet_outlined, label: 'Statement'),
      ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _maybePromptPassword());
    _loadLedgerFlag();
    _loadOrgName();
    try {
      _pushDismissed = html.window.localStorage['retailer_push_dismissed'] == '1';
    } catch (_) {}
    _loadPush();
  }

  Future<void> _loadPush() async {
    bool on = false;
    try {
      on = await PushService.isEnabled()
          .timeout(const Duration(seconds: 4), onTimeout: () => false);
    } catch (_) {}
    if (mounted) setState(() { _pushOn = on; _pushChecked = true; });
  }

  Future<void> _togglePush() async {
    if (_pushBusy) return;
    final r = ref.read(currentRetailerProvider);
    setState(() => _pushBusy = true);
    String msg;
    try {
      if (_pushOn) {
        await PushService.disable().timeout(const Duration(seconds: 15), onTimeout: () {});
        msg = 'Notifications turned off on this device.';
      } else {
        final err = await PushService
            .enable(orgId: r?.orgId ?? '', userId: r?.userId ?? '')
            .timeout(const Duration(seconds: 15), onTimeout: () => 'Timed out — try again.');
        msg = err ?? 'Notifications turned on. You will get order and update alerts here.';
      }
    } catch (_) {
      msg = 'Could not change notifications. Please try again.';
    }
    await _loadPush();
    if (mounted) {
      setState(() => _pushBusy = false);
      _snack(context, msg);
    }
  }

  void _dismissPushBanner() {
    try { html.window.localStorage['retailer_push_dismissed'] = '1'; } catch (_) {}
    setState(() => _pushDismissed = true);
  }

  List<PopupMenuEntry<String>> _accountItems() => [
        const PopupMenuItem(value: 'profile', child: Text('Profile')),
        const PopupMenuItem(value: 'password', child: Text('Change password')),
        const PopupMenuItem(value: 'pay', child: Text('Payment details')),
        if (PushService.isSupported)
          PopupMenuItem(
              value: 'push',
              child: Text(_pushOn ? 'Turn off notifications' : 'Turn on notifications')),
        const PopupMenuItem(value: 'signout', child: Text('Sign out')),
      ];

  Widget _pushBanner() {
    if (!_pushChecked || _pushOn || _pushDismissed || !PushService.isSupported) {
      return const SizedBox.shrink();
    }
    return Container(
      width: double.infinity,
      color: const Color(0xFFEEF4FF),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(children: [
        const Icon(Icons.notifications_active_outlined, size: 18, color: Color(0xFF1E3A8A)),
        const SizedBox(width: 10),
        const Expanded(
          child: Text('Get an alert when your order is accepted or your supplier posts an update.',
              style: TextStyle(fontSize: 12.5, color: Color(0xFF1E3A8A))),
        ),
        const SizedBox(width: 8),
        _pushBusy
            ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
            : TextButton(onPressed: _togglePush, child: const Text('Turn on')),
        IconButton(
          tooltip: 'Not now',
          icon: const Icon(Icons.close, size: 18),
          onPressed: _dismissPushBanner,
        ),
      ]),
    );
  }

  Widget _contentWithBanner() => Column(children: [
        _pushBanner(),
        Expanded(child: _content()),
      ]);

  Future<void> _loadOrgName() async {
    try {
      final res = await Supabase.instance.client.rpc('retailer_my_org');
      final m = res is Map ? Map<String, dynamic>.from(res) : null;
      final n = (m?['name'] as String?)?.trim();
      if (mounted && n != null && n.isNotEmpty) setState(() => _orgName = n);
    } catch (_) {}
  }

  Future<void> _showProfile() async {
    await showDialog(
        context: context, builder: (_) => const _ProfileDialog());
  }

  Future<void> _openOrderFlow() async {
    final ok = await showRetailerOrderFlow(context);
    if (ok == true && mounted) {
      _snack(context, 'Order placed. Our team will confirm it shortly.');
    }
  }

  Future<void> _loadLedgerFlag() async {
    try {
      final res =
          await Supabase.instance.client.rpc('retailer_ledger_enabled');
      if (mounted) setState(() => _ledgerEnabled = res == true);
    } catch (_) {
      // RPC not deployed yet / not permitted — keep the tab hidden.
    }
  }

  void _maybePromptPassword() {
    if (_promptedPwd) return;
    final r = ref.read(currentRetailerProvider);
    if (r != null && r.mustChangePassword) {
      _promptedPwd = true;
      _showChangePassword(forced: true);
    }
  }

  Future<void> _showChangePassword({bool forced = false}) async {
    final p1 = TextEditingController();
    final p2 = TextEditingController();
    bool saving = false;
    String? error;

    await showDialog(
      context: context,
      barrierDismissible: !forced,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => PopScope(
          canPop: !forced,
          child: AlertDialog(
            title: Text(forced ? 'Set a new password' : 'Change password'),
            content: SizedBox(
              width: 380,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (forced)
                    const Padding(
                      padding: EdgeInsets.only(bottom: 12),
                      child: Text(
                          'For security, please set your own password before continuing.',
                          style: TextStyle(
                              fontSize: 13, color: AppTheme.textSecondary)),
                    ),
                  TextField(
                    controller: p1,
                    obscureText: true,
                    decoration:
                        const InputDecoration(labelText: 'New password'),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: p2,
                    obscureText: true,
                    decoration:
                        const InputDecoration(labelText: 'Confirm password'),
                  ),
                  if (error != null) ...[
                    const SizedBox(height: 10),
                    Text(error!,
                        style: const TextStyle(
                            color: AppTheme.danger, fontSize: 12)),
                  ],
                ],
              ),
            ),
            actions: [
              if (!forced)
                TextButton(
                    onPressed: saving ? null : () => Navigator.pop(ctx),
                    child: const Text('Cancel')),
              ElevatedButton(
                onPressed: saving
                    ? null
                    : () async {
                        if (p1.text.length < 6) {
                          setS(() => error = 'At least 6 characters.');
                          return;
                        }
                        if (p1.text != p2.text) {
                          setS(() => error = 'Passwords do not match.');
                          return;
                        }
                        setS(() {
                          saving = true;
                          error = null;
                        });
                        try {
                          await ref
                              .read(retailerAuthControllerProvider.notifier)
                              .changePassword(p1.text);
                          if (ctx.mounted) Navigator.pop(ctx);
                        } catch (e) {
                          setS(() {
                            saving = false;
                            error = e
                                .toString()
                                .replaceFirst('Exception: ', '');
                          });
                        }
                      },
                child: saving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: Colors.white))
                    : const Text('Save'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _onAccountMenu(String v) {
    if (v == 'profile') _showProfile();
    if (v == 'password') _showChangePassword();
    if (v == 'pay') _showPayDetails(context);
    if (v == 'push') _togglePush();
    if (v == 'signout') {
      ref.read(retailerAuthControllerProvider.notifier).signOut();
    }
  }

  int _badgeFor(String label) => label == 'Updates'
      ? ref.watch(_unreadUpdatesProvider)
      : label == 'Complaints'
          ? ref.watch(_openComplaintsProvider)
          : 0;

  Widget _content() => IndexedStack(
        index: _tab.clamp(0, _tabs.length - 1),
        children: [
          _HomeTab(
              onPlaceOrder: _openOrderFlow,
              onOpenTab: (label) {
                final i = _tabs.indexWhere((t) => t.label == label);
                if (i >= 0) setState(() => _tab = i);
              }),
          const _MyOrdersTab(),
          const _NotificationsTab(),
          const _FilesTab(),
          const _OrdersTab(),
          const _ComplaintsTab(),
          const _LocationTab(),
          if (_ledgerEnabled) const _LedgerTab(),
        ],
      );

  @override
  Widget build(BuildContext context) {
    final retailer = ref.watch(currentRetailerProvider);
    final name = retailer?.name ?? 'Retailer';

    return LayoutBuilder(builder: (context, c) {
      if (c.maxWidth >= 900) return _wide(name);
      return _narrow(name);
    });
  }

  // ── Wide (desktop web): navy sidebar + content ──
  Widget _wide(String name) {
    final initials = name.trim().isEmpty
        ? 'R'
        : name
            .trim()
            .split(RegExp(r'\s+'))
            .take(2)
            .map((w) => w.characters.first.toUpperCase())
            .join();
    return Scaffold(
      backgroundColor: AppTheme.background,
      body: Row(children: [
        Container(
          width: 236,
          color: _navy,
          padding: const EdgeInsets.fromLTRB(16, 22, 16, 16),
          child: SafeArea(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 22),
                child: Row(children: [
                  const BrandLogo(size: 30, ring: true),
                  const SizedBox(width: 10),
                  const Text('Opstation',
                      style: TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w800,
                          fontSize: 18)),
                  const SizedBox(width: 8),
                  const ErpPill(),
                ]),
              ),
              Expanded(
                child: ListView(padding: EdgeInsets.zero, children: [
                  for (var i = 0; i < _tabs.length; i++)
                    _SideItem(
                      icon: _tabs[i].icon,
                      label: _tabs[i].label,
                      selected: _tab == i,
                      badge: _badgeFor(_tabs[i].label),
                      onTap: () => setState(() => _tab = i),
                    ),
                ]),
              ),
              if (_orgName != null)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.white.withOpacity(0.07),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Text('Your supplier',
                        style: TextStyle(
                            color: Color(0xFFB9C6E4), fontSize: 12)),
                    const SizedBox(height: 2),
                    Text(_orgName!,
                        style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w700,
                            fontSize: 14)),
                  ]),
                ),
              PopupMenuButton<String>(
                tooltip: 'Settings',
                onSelected: _onAccountMenu,
                itemBuilder: (_) => _accountItems(),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  child: Row(children: const [
                    Icon(Icons.settings_outlined,
                        size: 19, color: Color(0xFFB9C6E4)),
                    SizedBox(width: 12),
                    Text('Settings',
                        style: TextStyle(
                            color: Color(0xFFB9C6E4),
                            fontSize: 14,
                            fontWeight: FontWeight.w600)),
                  ]),
                ),
              ),
            ]),
          ),
        ),
        Expanded(
          child: SafeArea(
            child: Column(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(32, 22, 24, 12),
                child: Row(children: [
                  Expanded(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontWeight: FontWeight.w800,
                                  fontSize: 24,
                                  color: _navy)),
                          const SizedBox(height: 2),
                          Text(_tabs[_tab.clamp(0, _tabs.length - 1)].label == 'Home'
                              ? 'Here is where your account stands today'
                              : _tabs[_tab.clamp(0, _tabs.length - 1)].label,
                              style: const TextStyle(
                                  fontSize: 13, color: AppTheme.textSecondary)),
                        ]),
                  ),
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppTheme.primary,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 20, vertical: 16),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12)),
                    ),
                    icon: const Icon(Icons.add_shopping_cart, size: 18),
                    label: const Text('Place order',
                        style: TextStyle(fontWeight: FontWeight.w700)),
                    onPressed: _openOrderFlow,
                  ),
                  const SizedBox(width: 12),
                  PopupMenuButton<String>(
                    tooltip: 'Account',
                    onSelected: _onAccountMenu,
                    itemBuilder: (_) => _accountItems(),
                    child: CircleAvatar(
                      radius: 20,
                      backgroundColor: AppTheme.primary.withOpacity(0.10),
                      child: Text(initials,
                          style: const TextStyle(
                              color: AppTheme.primary,
                              fontWeight: FontWeight.w800)),
                    ),
                  ),
                ]),
              ),
              Expanded(child: _contentWithBanner()),
            ]),
          ),
        ),
      ]),
    );
  }

  // ── Narrow (phone): the original top bar + tab strip ──
  Widget _narrow(String name) {
    return Scaffold(
      backgroundColor: AppTheme.background,
      body: SafeArea(
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
              decoration: BoxDecoration(
                color: Colors.white,
                border:
                    Border(bottom: BorderSide(color: AppTheme.border, width: 1)),
              ),
              child: Row(children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: AppTheme.primary,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Icon(Icons.storefront_outlined,
                      color: Colors.white, size: 20),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(name,
                          style: const TextStyle(
                              fontWeight: FontWeight.w800, fontSize: 16)),
                      Text(_orgName == null ? 'Retailer Portal' : 'Supplier: $_orgName',
                          style: const TextStyle(
                              fontSize: 11, color: AppTheme.textSecondary)),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppTheme.primary,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 12),
                    ),
                    icon: const Icon(Icons.add_shopping_cart, size: 18),
                    label: const Text('Place Order'),
                    onPressed: _openOrderFlow,
                  ),
                ),
                PopupMenuButton<String>(
                  icon: const Icon(Icons.account_circle_outlined),
                  onSelected: _onAccountMenu,
                  itemBuilder: (_) => _accountItems(),
                ),
              ]),
            ),
            Container(
              color: Colors.white,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  children: [
                    for (var i = 0; i < _tabs.length; i++)
                      _TabButton(
                        icon: _tabs[i].icon,
                        label: _tabs[i].label,
                        selected: _tab == i,
                        badge: _badgeFor(_tabs[i].label),
                        onTap: () => setState(() => _tab = i),
                      ),
                  ],
                ),
              ),
            ),
            const Divider(height: 1),
            Expanded(child: _contentWithBanner()),
          ],
        ),
      ),
    );
  }
}

const Color _navy = Color(0xFF0B1B3A);

class _SideItem extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool selected;
  final int badge;
  final VoidCallback onTap;
  const _SideItem({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.badge = 0,
  });
  @override
  Widget build(BuildContext context) {
    final c = selected ? Colors.white : const Color(0xFFB9C6E4);
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Material(
        color: selected ? Colors.white.withOpacity(0.10) : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            child: Row(children: [
              Icon(icon, size: 19, color: c),
              const SizedBox(width: 12),
              Expanded(
                child: Text(label,
                    style: TextStyle(
                        color: c,
                        fontSize: 14,
                        fontWeight: FontWeight.w600)),
              ),
              if (badge > 0)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFFB400),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text('$badge',
                      style: const TextStyle(
                          color: _navy,
                          fontSize: 11,
                          fontWeight: FontWeight.w800)),
                ),
            ]),
          ),
        ),
      ),
    );
  }
}

class _TabButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool selected;
  final int badge;
  final VoidCallback onTap;
  const _TabButton({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.badge = 0,
  });
  @override
  Widget build(BuildContext context) {
    final c = selected ? AppTheme.primary : AppTheme.textSecondary;
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
                color: selected ? AppTheme.primary : Colors.transparent,
                width: 2.5),
          ),
        ),
        child: Row(children: [
          Icon(icon, size: 18, color: c),
          const SizedBox(width: 8),
          Text(label,
              style: TextStyle(
                  color: c,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  fontSize: 14)),
          if (badge > 0) ...[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: AppTheme.danger,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Text('$badge',
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontWeight: FontWeight.w700)),
            ),
          ],
        ]),
      ),
    );
  }
}

// ════════════════════════════════════════════════════════════════════
// Shared helpers
// ════════════════════════════════════════════════════════════════════
DateFormat get _df => DateFormat(orgTime('d MMM y, h:mm a'));

void _snack(BuildContext c, String m) {
  ScaffoldMessenger.of(c).showSnackBar(
      SnackBar(content: Text(m), behavior: SnackBarBehavior.floating));
}

Widget _empty(String msg, IconData icon) => Center(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 44, color: AppTheme.textSecondary.withOpacity(0.5)),
        const SizedBox(height: 12),
        Text(msg, style: const TextStyle(color: AppTheme.textSecondary)),
      ]),
    );

// ════════════════════════════════════════════════════════════════════
// Updates / Notifications
// ════════════════════════════════════════════════════════════════════
class _NotificationsTab extends ConsumerStatefulWidget {
  const _NotificationsTab();
  @override
  ConsumerState<_NotificationsTab> createState() => _NotificationsTabState();
}

class _NotificationsTabState extends ConsumerState<_NotificationsTab> {
  bool _loading = true;
  bool _unreadOnly = false;
  List<Map<String, dynamic>> _items = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _syncBadge() {
    final unread = _items.where((n) => n['read_at'] == null).length;
    ref.read(_unreadUpdatesProvider.notifier).state = unread;
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final res = await Supabase.instance.client.rpc('retailer_my_notifications');
      final list = (res as List?) ?? [];
      if (!mounted) return;
      setState(() {
        _items = list.map((e) => Map<String, dynamic>.from(e as Map)).toList();
        _loading = false;
      });
      _syncBadge();
    } catch (e) {
      if (mounted) setState(() => _loading = false);
      if (mounted) _snack(context, 'Could not load updates');
    }
  }

  Future<void> _markRead(Map<String, dynamic> n) async {
    if (n['read_at'] != null) return;
    try {
      await Supabase.instance.client.rpc('retailer_mark_notification_read',
          params: {'p_notification_id': n['id']});
      if (!mounted) return;
      setState(() => n['read_at'] = DateTime.now().toUtc().toIso8601String());
      _syncBadge();
    } catch (_) {}
  }

  Future<void> _open(Map<String, dynamic> n) async {
    await _markRead(n);
    final link = n['link_url'] as String?;
    final img = n['image_url'] as String?;
    if (link != null && link.isNotEmpty) {
      html.window.open(link, '_blank');
    } else if (img != null && img.isNotEmpty) {
      html.window.open(img, '_blank');
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    final visible =
        _unreadOnly ? _items.where((n) => n['read_at'] == null).toList() : _items;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Row(children: [
            ChoiceChip(
              label: const Text('All'),
              selected: !_unreadOnly,
              onSelected: (_) => setState(() => _unreadOnly = false),
            ),
            const SizedBox(width: 8),
            ChoiceChip(
              label: const Text('Unread'),
              selected: _unreadOnly,
              onSelected: (_) => setState(() => _unreadOnly = true),
            ),
            const Spacer(),
            TextButton.icon(
              onPressed: _load,
              icon: const Icon(Icons.refresh, size: 16),
              label: const Text('Refresh'),
            ),
          ]),
        ),
        Expanded(
          child: visible.isEmpty
              ? _empty(_unreadOnly ? 'No unread updates.' : 'No updates yet.',
                  Icons.notifications_off_outlined)
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                  itemCount: visible.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (_, i) {
                    final n = visible[i];
                    final unread = n['read_at'] == null;
                    final img = n['image_url'] as String?;
                    final link = (n['link_url'] as String?)?.isNotEmpty == true;
                    return Container(
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                            color: unread
                                ? AppTheme.primary.withOpacity(0.4)
                                : AppTheme.border),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          ListTile(
                            onTap: () => _open(n),
                            leading: CircleAvatar(
                              backgroundColor:
                                  AppTheme.primary.withOpacity(0.1),
                              child: Icon(
                                  unread
                                      ? Icons.mark_email_unread_outlined
                                      : Icons.mark_email_read_outlined,
                                  color: AppTheme.primary,
                                  size: 20),
                            ),
                            title: Text(n['title'] as String? ?? '',
                                style: TextStyle(
                                    fontWeight: unread
                                        ? FontWeight.w800
                                        : FontWeight.w600)),
                            subtitle: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if ((n['body'] as String?)?.isNotEmpty == true)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 2),
                                    child: Text(n['body'] as String),
                                  ),
                                const SizedBox(height: 4),
                                Text(
                                  n['created_at'] != null
                                      ? _df.format(
                                          DateTime.parse('${n['created_at']}')
                                              .toLocal())
                                      : '',
                                  style: const TextStyle(
                                      fontSize: 11,
                                      color: AppTheme.textSecondary),
                                ),
                              ],
                            ),
                            trailing: unread
                                ? IconButton(
                                    tooltip: 'Mark read',
                                    icon: const Icon(
                                        Icons.radio_button_unchecked,
                                        size: 18,
                                        color: AppTheme.textSecondary),
                                    onPressed: () => _markRead(n),
                                  )
                                : const Icon(Icons.check_circle,
                                    size: 18, color: Colors.green),
                          ),
                          if (img != null && img.isNotEmpty)
                            Padding(
                              padding:
                                  const EdgeInsets.fromLTRB(16, 0, 16, 16),
                              child: InkWell(
                                onTap: () {
                                  _markRead(n);
                                  html.window.open(img, '_blank');
                                },
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(8),
                                  child: Stack(
                                    alignment: Alignment.center,
                                    children: [
                                      Image.network(img,
                                          width: double.infinity,
                                          height: 160,
                                          fit: BoxFit.cover,
                                          errorBuilder: (_, __, ___) =>
                                              const SizedBox()),
                                      Container(
                                        padding: const EdgeInsets.all(6),
                                        decoration: BoxDecoration(
                                          color: Colors.black54,
                                          borderRadius:
                                              BorderRadius.circular(20),
                                        ),
                                        child: const Icon(Icons.zoom_out_map,
                                            color: Colors.white, size: 18),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          if (link)
                            Padding(
                              padding:
                                  const EdgeInsets.fromLTRB(16, 0, 16, 12),
                              child: Row(children: const [
                                Icon(Icons.open_in_new,
                                    size: 14, color: AppTheme.primary),
                                SizedBox(width: 6),
                                Text('Open link',
                                    style: TextStyle(
                                        color: AppTheme.primary,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600)),
                              ]),
                            ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

// ════════════════════════════════════════════════════════════════════
// Files
// ════════════════════════════════════════════════════════════════════
class _FilesTab extends ConsumerStatefulWidget {
  const _FilesTab();
  @override
  ConsumerState<_FilesTab> createState() => _FilesTabState();
}

class _FilesTabState extends ConsumerState<_FilesTab> {
  bool _loading = true;
  List<Map<String, dynamic>> _files = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final res = await Supabase.instance.client.rpc('retailer_my_files');
      final list = (res as List?) ?? [];
      if (!mounted) return;
      setState(() {
        _files = list.map((e) => Map<String, dynamic>.from(e as Map)).toList();
        _loading = false;
      });
    } catch (e) {
      if (mounted) setState(() => _loading = false);
      if (mounted) _snack(context, 'Could not load files');
    }
  }

  IconData _iconFor(String? type) {
    switch (type) {
      case 'pdf':
        return Icons.picture_as_pdf_outlined;
      case 'video':
        return Icons.movie_outlined;
      default:
        return Icons.image_outlined;
    }
  }

  Future<void> _view(Map<String, dynamic> f) async {
    try {
      final res = await Supabase.instance.client.functions
          .invoke('retailer-file-url', body: {'fileId': f['id']});
      final url = (res.data is Map) ? res.data['url'] as String? : null;
      if (url == null || url.isEmpty) {
        if (mounted) _snack(context, 'Could not open file');
        return;
      }
      html.window.open(url, '_blank');
    } catch (e) {
      if (mounted) _snack(context, 'Could not open file');
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_files.isEmpty) {
      return _empty('No files shared with you yet.', Icons.folder_off_outlined);
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.separated(
        padding: const EdgeInsets.all(16),
        itemCount: _files.length,
        separatorBuilder: (_, __) => const SizedBox(height: 8),
        itemBuilder: (_, i) {
          final f = _files[i];
          final type = f['file_type'] as String?;
          return Container(
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AppTheme.border),
            ),
            child: ListTile(
              leading: CircleAvatar(
                backgroundColor: AppTheme.primary.withOpacity(0.1),
                child: Icon(_iconFor(type), color: AppTheme.primary),
              ),
              title: Text(f['title'] as String? ?? '',
                  style: const TextStyle(fontWeight: FontWeight.w700)),
              subtitle: Text(
                [
                  (type ?? 'file').toUpperCase(),
                  if (f['created_at'] != null)
                    _df.format(DateTime.parse('${f['created_at']}').toLocal()),
                ].join('  •  '),
                style: const TextStyle(fontSize: 12),
              ),
              trailing: IconButton(
                icon: const Icon(Icons.open_in_new, size: 18),
                tooltip: 'Open',
                onPressed: () => _view(f),
              ),
            ),
          );
        },
      ),
    );
  }
}

// ════════════════════════════════════════════════════════════════════
// Invoices (read-only list + openable PDF, same renderer as staff)
// ════════════════════════════════════════════════════════════════════
class _OrdersTab extends ConsumerStatefulWidget {
  const _OrdersTab();
  @override
  ConsumerState<_OrdersTab> createState() => _OrdersTabState();
}

class _OrdersTabState extends ConsumerState<_OrdersTab> {
  bool _loading = true;
  String? _openingId;
  List<Map<String, dynamic>> _invoices = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final res = await Supabase.instance.client.rpc('retailer_my_invoices');
      final list = (res as List?) ?? [];
      if (!mounted) return;
      setState(() {
        _invoices =
            list.map((e) => Map<String, dynamic>.from(e as Map)).toList();
        _loading = false;
      });
    } catch (e) {
      if (mounted) setState(() => _loading = false);
      if (mounted) _snack(context, 'Could not load invoices');
    }
  }

  Future<void> _openPdf(Map<String, dynamic> inv) async {
    setState(() => _openingId = inv['id'] as String?);
    try {
      final res = await Supabase.instance.client.rpc('retailer_invoice_detail',
          params: {'p_invoice_id': inv['id']});
      final m = Map<String, dynamic>.from(res as Map);
      await _printPortalVoucher(m,
          isReturn: false,
          retailerName: ref.read(currentRetailerProvider)?.name);
    } catch (e) {
      if (mounted) _snack(context, 'Could not open invoice');
    } finally {
      if (mounted) setState(() => _openingId = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_invoices.isEmpty) {
      return _empty('No invoices yet.', Icons.receipt_long_outlined);
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.separated(
        padding: const EdgeInsets.all(16),
        itemCount: _invoices.length,
        separatorBuilder: (_, __) => const SizedBox(height: 8),
        itemBuilder: (_, i) {
          final inv = _invoices[i];
          final total = (inv['grand_total'] as num?);
          final opening = _openingId == inv['id'];
          return Container(
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AppTheme.border),
            ),
            child: ListTile(
              onTap: opening ? null : () => _openPdf(inv),
              leading: CircleAvatar(
                backgroundColor: AppTheme.primary.withOpacity(0.1),
                child: const Icon(Icons.description_outlined,
                    color: AppTheme.primary),
              ),
              title: Text(inv['voucher_number'] as String? ?? 'Invoice',
                  style: const TextStyle(fontWeight: FontWeight.w700)),
              subtitle: Text(
                [
                  if (total != null) 'Rs ${money(total)}',
                  if (inv['voucher_date'] != null)
                    DateFormat('d MMM yyyy')
                        .format(DateTime.parse('${inv['voucher_date']}')),
                ].join('  •  '),
                style: const TextStyle(fontSize: 12),
              ),
              trailing: opening
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.picture_as_pdf_outlined,
                      size: 20, color: AppTheme.primary),
            ),
          );
        },
      ),
    );
  }
}

// ════════════════════════════════════════════════════════════════════
// Complaints
// ════════════════════════════════════════════════════════════════════
class _ComplaintsTab extends ConsumerStatefulWidget {
  const _ComplaintsTab();
  @override
  ConsumerState<_ComplaintsTab> createState() => _ComplaintsTabState();
}

class _ComplaintsTabState extends ConsumerState<_ComplaintsTab> {
  bool _loading = true;
  List<Map<String, dynamic>> _items = [];
  RealtimeChannel? _channel;

  @override
  void initState() {
    super.initState();
    _load();
    // Live status changes (resolve / in progress on the web admin) — RLS scopes
    // the stream to this retailer's own complaints.
    _channel = Supabase.instance.client
        .channel('retailer_complaints_portal')
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'crm_complaints',
          callback: (_) => _load(),
        )
        .subscribe();
  }

  @override
  void dispose() {
    final ch = _channel;
    if (ch != null) Supabase.instance.client.removeChannel(ch);
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final res = await Supabase.instance.client.rpc('retailer_my_complaints');
      final list = (res as List?) ?? [];
      if (!mounted) return;
      setState(() {
        _items = list.map((e) => Map<String, dynamic>.from(e as Map)).toList();
        _loading = false;
      });
      final open = _items
          .where((c) => c['status'] == 'open' || c['status'] == 'in_progress')
          .length;
      ref.read(_openComplaintsProvider.notifier).state = open;
    } catch (e) {
      if (mounted) setState(() => _loading = false);
      if (mounted) _snack(context, 'Could not load complaints');
    }
  }

  Future<void> _logDialog() async {
    final subject = TextEditingController();
    final desc = TextEditingController();
    bool saving = false;
    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('Raise a complaint'),
          content: SizedBox(
            width: 420,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              TextField(
                controller: subject,
                decoration: const InputDecoration(labelText: 'Subject *'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: desc,
                maxLines: 4,
                decoration: const InputDecoration(labelText: 'Details'),
              ),
            ]),
          ),
          actions: [
            TextButton(
                onPressed: saving ? null : () => Navigator.pop(ctx),
                child: const Text('Cancel')),
            ElevatedButton(
              onPressed: saving
                  ? null
                  : () async {
                      if (subject.text.trim().isEmpty) {
                        _snack(ctx, 'Subject is required');
                        return;
                      }
                      setS(() => saving = true);
                      try {
                        await Supabase.instance.client.rpc(
                          'retailer_log_complaint',
                          params: {
                            'p_subject': subject.text.trim(),
                            'p_description': desc.text.trim(),
                          },
                        );
                        if (ctx.mounted) Navigator.pop(ctx);
                        _load();
                      } catch (e) {
                        setS(() => saving = false);
                        _snack(ctx, 'Could not submit');
                      }
                    },
              child: saving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.white))
                  : const Text('Submit'),
            ),
          ],
        ),
      ),
    );
  }

  Color _statusColor(String s) {
    switch (s) {
      case 'resolved':
      case 'closed':
        return Colors.green;
      case 'in_progress':
        return Colors.orange;
      default:
        return AppTheme.primary;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _logDialog,
        backgroundColor: AppTheme.primary,
        icon: const Icon(Icons.add),
        label: const Text('Raise complaint'),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _items.isEmpty
              ? _empty('No complaints raised.', Icons.check_circle_outline)
              : RefreshIndicator(
                  onRefresh: _load,
                  child: ListView.separated(
                    padding: const EdgeInsets.all(16),
                    itemCount: _items.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (_, i) =>
                        _ComplaintCardWeb(complaint: _items[i]),
                  ),
                ),
    );
  }
}

// ════════════════════════════════════════════════════════════════════
// Location
// ════════════════════════════════════════════════════════════════════
class _LocationTab extends ConsumerStatefulWidget {
  const _LocationTab();
  @override
  ConsumerState<_LocationTab> createState() => _LocationTabState();
}

class _LocationTabState extends ConsumerState<_LocationTab> {
  bool _loading = true;
  bool _sharing = false;
  Map<String, dynamic>? _profile;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final res = await Supabase.instance.client.rpc('retailer_my_profile');
      final list = (res as List?) ?? [];
      if (!mounted) return;
      setState(() {
        _profile = list.isNotEmpty
            ? Map<String, dynamic>.from(list.first as Map)
            : null;
        _loading = false;
      });
    } catch (e) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _share() async {
    setState(() => _sharing = true);
    try {
      final pos = await html.window.navigator.geolocation.getCurrentPosition(
        enableHighAccuracy: true,
        timeout: const Duration(seconds: 15),
      );
      final lat = pos.coords?.latitude?.toDouble();
      final lng = pos.coords?.longitude?.toDouble();
      if (lat == null || lng == null) throw Exception('No coordinates');
      await Supabase.instance.client.rpc('retailer_update_location',
          params: {'p_lat': lat, 'p_lng': lng});
      if (mounted) _snack(context, 'Location shared');
      await _load();
    } catch (e) {
      if (mounted) {
        _snack(context, 'Could not get location — check browser permission');
      }
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    final allowed =
        (_profile?['location_capture_allowed'] as bool?) ?? false;
    final lat = _profile?['latitude'];
    final lng = _profile?['longitude'];
    final updated = _profile?['location_updated_at'];

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.location_on_outlined,
                size: 56, color: AppTheme.primary.withOpacity(0.7)),
            const SizedBox(height: 16),
            if (!allowed) ...[
              const Text('Location sharing is turned off',
                  style:
                      TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
              const SizedBox(height: 8),
              const Text(
                'Your supplier hasn’t enabled location sharing for your shop.',
                textAlign: TextAlign.center,
                style: TextStyle(color: AppTheme.textSecondary),
              ),
            ] else ...[
              const Text('Share your shop location',
                  style:
                      TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
              const SizedBox(height: 8),
              const Text(
                'This helps your supplier route deliveries to you accurately.',
                textAlign: TextAlign.center,
                style: TextStyle(color: AppTheme.textSecondary),
              ),
              if (lat != null && lng != null) ...[
                const SizedBox(height: 16),
                Text('Current pin: $lat, $lng',
                    style: const TextStyle(fontSize: 12)),
                if (updated != null)
                  Text(
                    'Updated ${_df.format(DateTime.parse('$updated').toLocal())}',
                    style: const TextStyle(
                        fontSize: 11, color: AppTheme.textSecondary),
                  ),
                const SizedBox(height: 16),
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: SizedBox(
                    width: MediaQuery.of(context).size.width < 600
                        ? MediaQuery.of(context).size.width - 48
                        : 520,
                    height: 260,
                    child: FlutterMap(
                      options: MapOptions(
                        initialCenter: LatLng(
                            (lat as num).toDouble(), (lng as num).toDouble()),
                        initialZoom: 16,
                        interactionOptions: const InteractionOptions(
                            flags: InteractiveFlag.pinchZoom |
                                InteractiveFlag.drag |
                                InteractiveFlag.doubleTapZoom),
                      ),
                      children: [
                        appTileLayer(userAgent: 'app.opstation.web'),
                        mapAttribution(),
                        MarkerLayer(markers: [
                          Marker(
                            point: LatLng((lat).toDouble(), (lng).toDouble()),
                            width: 40,
                            height: 40,
                            child: const Icon(Icons.location_on,
                                color: AppTheme.danger, size: 40),
                          ),
                        ]),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 20),
              ElevatedButton.icon(
                onPressed: _sharing ? null : _share,
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppTheme.primary,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(
                      horizontal: 24, vertical: 14),
                ),
                icon: _sharing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: Colors.white))
                    : const Icon(Icons.my_location),
                label: Text(lat == null
                    ? 'Share my location'
                    : 'Update my location'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// ════════════════════════════════════════════════════════════════════
// Ledger (shown only when the admin enabled it for this retailer)
// ════════════════════════════════════════════════════════════════════
class _LedgerTab extends ConsumerStatefulWidget {
  const _LedgerTab();
  @override
  ConsumerState<_LedgerTab> createState() => _LedgerTabState();
}

class _LedgerTabState extends ConsumerState<_LedgerTab> {
  bool _loading = true;
  bool _allowed = true;
  String? _openingKey;
  List<Map<String, dynamic>> _entries = [];
  double _debit = 0, _credit = 0, _balance = 0;

  /// Open the PDF for a Sales Invoice or Sale Return ledger row — same renderer
  /// and detail RPCs the Invoices tab uses.
  Future<void> _openDoc(Map<String, dynamic> e) async {
    final isReturn = e['type'] == 'Sale Return';
    final id = isReturn ? e['return_id'] : e['invoice_id'];
    if (id == null) return;
    setState(() => _openingKey = id.toString());
    try {
      final res = await Supabase.instance.client.rpc(
        isReturn ? 'retailer_return_detail' : 'retailer_invoice_detail',
        params: isReturn ? {'p_return_id': id} : {'p_invoice_id': id},
      );
      final m = Map<String, dynamic>.from(res as Map);
      await _printPortalVoucher(m,
          isReturn: isReturn,
          retailerName: ref.read(currentRetailerProvider)?.name,
          fallbackNumber: e['voucher']?.toString());
    } catch (_) {
      if (mounted) _snack(context, 'Could not open the document');
    } finally {
      if (mounted) setState(() => _openingKey = null);
    }
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  static String _num(Map m, List<String> keys) {
    for (final k in keys) {
      final val = m[k];
      if (val == null) continue;
      final s = val.toString();
      if (s.isNotEmpty && s != 'null' && DateTime.tryParse(s) != null) return s;
    }
    return '';
  }

  static double _amt(Map m, List<String> keys) {
    for (final k in keys) {
      final v = m[k];
      if (v is num) return v.toDouble();
      if (v is String) {
        final p = double.tryParse(v);
        if (p != null) return p;
      }
    }
    return 0;
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final res = await Supabase.instance.client.rpc('retailer_my_ledger');
      final m = res is Map ? Map<String, dynamic>.from(res) : <String, dynamic>{};
      if (m['visible'] == false) {
        if (mounted) setState(() { _allowed = false; _loading = false; });
        return;
      }
      final entries = _build(m);
      double d = 0, c = 0, bal = 0;
      for (final e in entries) {
        d += e['debit'] as double;
        c += e['credit'] as double;
        bal += (e['debit'] as double) - (e['credit'] as double);
        e['balance'] = bal;
      }
      if (!mounted) return;
      setState(() {
        _entries = entries;
        _debit = d;
        _credit = c;
        _balance = bal;
        _loading = false;
      });
    } catch (e) {
      if (mounted) setState(() => _loading = false);
      if (mounted) _snack(context, 'Could not load ledger');
    }
  }

  // Same sourcing/netting the staff ledger uses, over the raw rows the RPC
  // returns. Debit = owed by customer, Credit = paid/returned.
  List<Map<String, dynamic>> _build(Map<String, dynamic> m) {
    final out = <Map<String, dynamic>>[];
    List asList(String k) => (m[k] as List?) ?? const [];

    for (final raw in asList('sales_invoices')) {
      final si = Map<String, dynamic>.from(raw as Map);
      if (si['is_voided'] == true) continue;
      final total = _amt(si, const ['total', 'total_amount', 'grand_total', 'net_amount']);
      if (total <= 0) continue;
      out.add({
        'date': _num(si, const ['voucher_date', 'invoice_date', 'si_date', 'date', 'posted_at', 'created_at']),
        'voucher': (si['invoice_number'] ?? si['voucher_number'] ?? si['si_number'] ?? '').toString(),
        'description': (si['remarks'] as String?)?.trim() ?? '',
        'debit': total, 'credit': 0.0, 'type': 'Sales Invoice',
        'invoice_id': si['id'],
      });
    }

    final pos = [for (final t in asList('pos_transactions')) Map<String, dynamic>.from(t as Map)];
    final posById = {for (final t in pos) if (t['id'] is String) t['id'] as String: t};
    for (final t in pos) {
      final ttype = (t['transaction_type'] as String?) ?? 'sale';
      final raw = _amt(t, const ['total']);
      if (ttype == 'expense' || raw == 0) continue;
      final vno = (t['transaction_number'] as String?)?.isNotEmpty == true
          ? t['transaction_number'] as String
          : 'POS';
      final amt = raw.abs();
      final isReturn = ttype == 'return' || raw < 0;
      final dateStr = (t['transacted_at'] ?? t['created_at'] ?? '').toString();
      if (isReturn) {
        out.add({'date': dateStr, 'voucher': vno, 'description': '', 'debit': 0.0, 'credit': amt, 'type': 'POS Return'});
        double cashRefund = amt;
        Map<String, dynamic>? orig;
        for (final f in const ['reference_transaction_id', 'original_transaction_id', 'parent_transaction_id', 'ref_transaction_id', 'reference_id']) {
          final rid = t[f];
          if (rid is String && posById[rid] != null) { orig = posById[rid]; break; }
        }
        if (orig != null) {
          final ot = _amt(orig, const ['total']);
          final op = orig['amount_paid'] == null ? ot : _amt(orig, const ['amount_paid']);
          cashRefund = (amt - (ot - op)).clamp(0.0, amt).toDouble();
        }
        if (cashRefund > 0) {
          out.add({'date': dateStr, 'voucher': vno, 'description': 'Cash refund', 'debit': cashRefund, 'credit': 0.0, 'type': 'POS Refund (Cash)'});
        }
      } else {
        out.add({'date': dateStr, 'voucher': vno, 'description': '', 'debit': amt, 'credit': 0.0, 'type': 'POS Sale'});
        final paid = (t['amount_paid'] == null ? amt : _amt(t, const ['amount_paid'])).clamp(0.0, amt).toDouble();
        if (paid > 0) {
          out.add({'date': dateStr, 'voucher': vno, 'description': 'Paid at POS', 'debit': 0.0, 'credit': paid, 'type': 'POS Payment'});
        }
      }
    }

    for (final raw in asList('sales_return_invoices')) {
      final sr = Map<String, dynamic>.from(raw as Map);
      if (sr['is_voided'] == true) continue;
      final total = _amt(sr, const ['total', 'total_amount', 'grand_total', 'amount', 'net_amount', 'return_total', 'refund_amount', 'value', 'subtotal']);
      if (total <= 0) continue;
      out.add({
        'date': _num(sr, const ['return_date', 'invoice_date', 'voucher_date', 'sri_date', 'srn_date', 'date', 'posted_at', 'created_at']),
        'voucher': (sr['invoice_number'] ?? sr['return_number'] ?? sr['srn_number'] ?? sr['sri_number'] ?? sr['voucher_number'] ?? sr['return_no'] ?? '').toString(),
        'description': (sr['remarks'] as String?)?.trim() ?? '',
        'debit': 0.0, 'credit': total, 'type': 'Sale Return',
        'return_id': sr['id'],
      });
    }

    for (final raw in asList('crv')) {
      final r = Map<String, dynamic>.from(raw as Map);
      out.add({
        'date': (r['date'] ?? '').toString(),
        'voucher': (r['voucher'] ?? '').toString(),
        'description': (r['description'] as String?)?.trim() ?? '',
        'debit': 0.0, 'credit': _amt(r, const ['amount']), 'type': 'Receipt (CRV)',
      });
    }
    for (final raw in asList('cpv')) {
      final r = Map<String, dynamic>.from(raw as Map);
      out.add({
        'date': (r['date'] ?? '').toString(),
        'voucher': (r['voucher'] ?? '').toString(),
        'description': (r['description'] as String?)?.trim() ?? '',
        'debit': _amt(r, const ['amount']), 'credit': 0.0, 'type': 'Payment (CPV)',
      });
    }
    for (final raw in asList('jv')) {
      final r = Map<String, dynamic>.from(raw as Map);
      final ref = (r['reference_type'] as String?) ?? 'jv';
      final opening = ref == 'opening_jv' || ref == 'opening_balance';
      out.add({
        'date': (r['date'] ?? '').toString(),
        'voucher': (r['voucher'] ?? '').toString(),
        'description': (r['description'] as String?)?.trim() ?? '',
        'debit': _amt(r, const ['debit']), 'credit': _amt(r, const ['credit']),
        'type': opening ? 'Opening Balance' : 'Journal (JV)',
      });
    }

    int seq(Map e) => (e['type'] == 'POS Payment' || e['type'] == 'POS Refund (Cash)') ? 1 : 0;
    out.sort((a, b) {
      final d = (a['date'] as String).compareTo(b['date'] as String);
      return d != 0 ? d : seq(a).compareTo(seq(b));
    });
    return out;
  }

  String _fmtDate(String iso) {
    final d = DateTime.tryParse(iso);
    return d == null ? '-' : DateFormat('d MMM yyyy').format(d.toLocal());
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (!_allowed) {
      return _empty('Ledger is not available for your account.',
          Icons.account_balance_wallet_outlined);
    }
    if (_entries.isEmpty) {
      return _empty('No ledger entries yet.',
          Icons.account_balance_wallet_outlined);
    }
    return Column(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Row(children: [
          Expanded(
            child: Wrap(spacing: 10, runSpacing: 8, children: [
              _stat('Total Debit', _debit, AppTheme.primary),
              _stat('Total Credit', _credit, AppTheme.success),
              _stat('Balance', _balance, _balance >= 0 ? AppTheme.danger : AppTheme.success),
            ]),
          ),
          OutlinedButton.icon(
            onPressed: _printLedger,
            icon: const Icon(Icons.print_outlined, size: 16),
            label: const Text('Print / PDF'),
          ),
        ]),
      ),
      const Divider(height: 1),
      Expanded(
        child: RefreshIndicator(
          onRefresh: _load,
          child: ListView.separated(
            padding: const EdgeInsets.all(16),
            itemCount: _entries.length,
            separatorBuilder: (_, __) => const SizedBox(height: 6),
            itemBuilder: (_, i) {
              final e = _entries[i];
              final debit = e['debit'] as double;
              final credit = e['credit'] as double;
              final docId =
                  e['type'] == 'Sale Return' ? e['return_id'] : e['invoice_id'];
              final canOpen = (e['type'] == 'Sales Invoice' ||
                      e['type'] == 'Sale Return') &&
                  docId != null;
              final opening =
                  _openingKey != null && _openingKey == docId?.toString();
              return Material(
                color: Colors.white,
                borderRadius: BorderRadius.circular(10),
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: canOpen && !opening ? () => _openDoc(e) : null,
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: AppTheme.border),
                    ),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    child: Row(children: [
                      Expanded(
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(children: [
                                Flexible(
                                  child: Text(
                                    [
                                      if ((e['voucher'] as String).isNotEmpty)
                                        e['voucher'],
                                      e['type'],
                                    ].join('  •  '),
                                    style: const TextStyle(
                                        fontWeight: FontWeight.w700,
                                        fontSize: 13),
                                  ),
                                ),
                                if (canOpen) ...[
                                  const SizedBox(width: 6),
                                  opening
                                      ? const SizedBox(
                                          width: 12,
                                          height: 12,
                                          child: CircularProgressIndicator(
                                              strokeWidth: 2))
                                      : const Icon(Icons.picture_as_pdf_outlined,
                                          size: 15, color: AppTheme.primary),
                                ],
                              ]),
                              const SizedBox(height: 2),
                              Text(
                                [
                                  _fmtDate(e['date'] as String),
                                  if ((e['description'] as String).isNotEmpty)
                                    e['description'],
                                ].join('  •  '),
                                style: const TextStyle(
                                    fontSize: 11, color: AppTheme.textSecondary),
                              ),
                            ]),
                      ),
                      const SizedBox(width: 10),
                      Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                        Text(
                          debit > 0 ? 'Dr ${money(debit)}' : 'Cr ${money(credit)}',
                          style: TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 13,
                              color: debit > 0
                                  ? AppTheme.primary
                                  : AppTheme.success),
                        ),
                        const SizedBox(height: 2),
                        Text('Bal ${money(e['balance'] as double)}',
                            style: const TextStyle(
                                fontSize: 11, color: AppTheme.textSecondary)),
                      ]),
                    ]),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    ]);
  }

  Widget _stat(String label, double v, Color c) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.white,
          border: Border.all(color: AppTheme.border),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          Text(label.toUpperCase(),
              style: const TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: AppTheme.textSecondary, letterSpacing: 0.4)),
          const SizedBox(height: 2),
          Text('Rs ${money(v)}', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c)),
        ]),
      );

  void _printLedger() {
    final name = ref.read(currentRetailerProvider)?.name ?? 'Customer';
    final gen = DateFormat(orgTime('d MMM yyyy, h:mm a')).format(DateTime.now());
    final rows = StringBuffer();
    for (final e in _entries) {
      final debit = e['debit'] as double;
      final credit = e['credit'] as double;
      rows.write('<tr>'
          '<td>${_fmtDate(e['date'] as String)}</td>'
          '<td>${e['voucher']}</td>'
          '<td>${e['description']}</td>'
          '<td>${e['type']}</td>'
          '<td class="num">${debit > 0 ? 'Rs ' + money(debit) : '-'}</td>'
          '<td class="num">${credit > 0 ? 'Rs ' + money(credit) : '-'}</td>'
          '<td class="num">Rs ${money(e['balance'] as double)}</td>'
          '</tr>');
    }
    final doc = '<!DOCTYPE html><html><head><meta charset="UTF-8"><title>${name}_Ledger</title>'
        '<style>@page{margin:0}'
        '.no-print{margin-bottom:10px}.no-print button{padding:6px 14px;font-size:13px;cursor:pointer}'
        '@media print{.no-print{display:none}}'
        'body{font-family:Arial,sans-serif;padding:16px;font-size:10px;color:#000}'
        '.header{border-bottom:2px solid #000;padding-bottom:8px;margin-bottom:10px}'
        'h1{font-size:18px;margin:0 0 4px 0}.info{font-size:10px;margin:2px 0}'
        'table{width:100%;border-collapse:collapse}'
        'th,td{padding:4px 6px;border-bottom:1px solid #ddd;text-align:left;font-size:9.5px}'
        'th{background:#f5f5f5;font-weight:700;border-bottom:1.5px solid #000}'
        '.num{text-align:right;white-space:nowrap}'
        'tfoot td{font-weight:800;background:#f5f5f5;border-top:2px solid #000}'
        '</style></head><body>'
        '<div class="no-print"><button onclick="window.print()">Print / Save as PDF</button></div>'
        '<div class="header"><h1>Account Ledger</h1>'
        '<div class="info"><strong>Customer:</strong> $name</div>'
        '<div class="info"><strong>Generated:</strong> $gen</div></div>'
        '<table><thead><tr><th>Date</th><th>Voucher</th><th>Description</th><th>Type</th>'
        '<th class="num">Debit</th><th class="num">Credit</th><th class="num">Balance</th></tr></thead>'
        '<tbody>$rows</tbody>'
        '<tfoot><tr><td colspan="4">${_entries.length} entries</td>'
        '<td class="num">Rs ${money(_debit)}</td><td class="num">Rs ${money(_credit)}</td>'
        '<td class="num">Rs ${money(_balance)}</td></tr></tfoot>'
        '</table></body></html>';
    final blob = html.Blob([doc], 'text/html;charset=utf-8');
    final url = html.Url.createObjectUrlFromBlob(blob);
    html.window.open(url, '_blank');
    Future.delayed(const Duration(seconds: 5), () => html.Url.revokeObjectUrl(url));
  }
}

// ════════════════════════════════════════════════════════════════════
// Home — balance, limit, aging + Place Order (mirrors the mobile home)
// ════════════════════════════════════════════════════════════════════
class _HomeTab extends ConsumerStatefulWidget {
  final VoidCallback onPlaceOrder;
  final void Function(String label)? onOpenTab;
  const _HomeTab({required this.onPlaceOrder, this.onOpenTab});
  @override
  ConsumerState<_HomeTab> createState() => _HomeTabState();
}

class _HomeTabState extends ConsumerState<_HomeTab> {
  bool _loading = true;
  Map<String, dynamic>? _a;
  List<Map<String, dynamic>> _recent = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final res = await Supabase.instance.client.rpc('retailer_my_aging');
      if (!mounted) return;
      setState(() {
        _a = res is Map ? Map<String, dynamic>.from(res) : null;
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
    try {
      final l = await _fetchMyOrders();
      if (mounted) setState(() => _recent = l.take(4).toList());
    } catch (_) {}
  }

  double _d(dynamic v) => (v as num?)?.toDouble() ?? 0;

  Color _agingColor(int b) {
    switch (b) {
      case 0:
        return Colors.teal;
      case 1:
        return Colors.amber.shade700;
      case 2:
        return Colors.orange.shade700;
      case 3:
        return Colors.deepOrange;
      default:
        return AppTheme.danger;
    }
  }

  Widget _card({required Widget child, EdgeInsets? pad}) => Container(
        width: double.infinity,
        padding: pad ?? const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: AppTheme.border),
        ),
        child: child,
      );

  Widget _hero(double total, double limit, bool overLimit, double usage) {
    const mute = Color(0xFF9FB3DD);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
            colors: [Color(0xFF0B1B3A), Color(0xFF17336B)],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Text('OUTSTANDING BALANCE',
              style: TextStyle(
                  fontSize: 12,
                  letterSpacing: 0.6,
                  fontWeight: FontWeight.w600,
                  color: mute)),
          if (overLimit) ...[
            const SizedBox(width: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                  color: AppTheme.danger,
                  borderRadius: BorderRadius.circular(20)),
              child: const Text('Over Limit',
                  style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w800,
                      color: Colors.white)),
            ),
          ],
          const Spacer(),
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFFFB400),
              foregroundColor: const Color(0xFF0B1B3A),
              elevation: 0,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10)),
            ),
            icon: const Icon(Icons.account_balance_outlined, size: 18),
            label: const Text('Pay',
                style: TextStyle(fontWeight: FontWeight.w800)),
            onPressed: () => _showPayDetails(context),
          ),
        ]),
        const SizedBox(height: 8),
        Text('Rs ${money(total)}',
            style: const TextStyle(
                fontSize: 40, fontWeight: FontWeight.w800, color: Colors.white)),
        if (limit > 0) ...[
          const SizedBox(height: 16),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: LinearProgressIndicator(
              value: usage,
              minHeight: 8,
              backgroundColor: Colors.white.withOpacity(0.15),
              color: overLimit ? AppTheme.danger : const Color(0xFFFFB400),
            ),
          ),
          const SizedBox(height: 8),
          Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
            Text('${(usage * 100).round()}% of credit limit used',
                style: const TextStyle(fontSize: 12, color: mute)),
            Text('Credit limit: Rs ${money(limit)}',
                style: const TextStyle(fontSize: 12, color: mute)),
          ]),
        ],
      ]),
    );
  }

  Widget _aging(List<(String, double, int)> buckets, double total) {
    return _card(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('How old is your balance',
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
        const SizedBox(height: 10),
        for (final b in buckets)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 10),
            decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: AppTheme.border))),
            child: Row(children: [
              Container(
                  height: 10,
                  width: 10,
                  decoration: BoxDecoration(
                      color: _agingColor(b.$3), shape: BoxShape.circle)),
              const SizedBox(width: 10),
              Expanded(
                  child: Text(b.$1, style: const TextStyle(fontSize: 13.5))),
              Text('Rs ${money(b.$2)}',
                  style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: b.$2 > 0 ? FontWeight.w800 : FontWeight.w400,
                      color: b.$2 > 0 ? null : AppTheme.textSecondary)),
            ]),
          ),
        if (total > 0) ...[
          const SizedBox(height: 14),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: SizedBox(
              height: 10,
              child: Row(children: [
                for (final b in buckets)
                  if (b.$2 > 0)
                    Expanded(
                        flex: ((b.$2 / total) * 1000).round().clamp(1, 1000),
                        child: Container(color: _agingColor(b.$3))),
              ]),
            ),
          ),
        ],
      ]),
    );
  }

  Widget _quick(IconData icon, String label, String tab) => Expanded(
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: widget.onOpenTab == null ? null : () => widget.onOpenTab!(tab),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 14),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AppTheme.border),
            ),
            child: Row(children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                    color: AppTheme.primary.withOpacity(0.10),
                    borderRadius: BorderRadius.circular(10)),
                child: Icon(icon, size: 18, color: AppTheme.primary),
              ),
              const SizedBox(width: 10),
              Expanded(
                  child: Text(label,
                      style: const TextStyle(
                          fontSize: 13.5, fontWeight: FontWeight.w700))),
              const Icon(Icons.chevron_right,
                  size: 18, color: AppTheme.textSecondary),
            ]),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    final total = _d(_a?['total']);
    final limit = _d(_a?['credit_limit']);
    final overLimit = limit > 0 && total > limit;
    final usage = limit > 0 ? (total / limit).clamp(0.0, 1.0) : 0.0;
    final buckets = <(String, double, int)>[
      ('0–30 days', _d(_a?['cur']), 0),
      ('31–60 days', _d(_a?['b1']), 1),
      ('61–90 days', _d(_a?['b2']), 2),
      ('91–120 days', _d(_a?['b3']), 3),
      ('Over 120 days', _d(_a?['b4']), 4),
    ];

    final warn = overLimit
        ? Container(
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Colors.amber.withOpacity(0.14),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.amber.withOpacity(0.5)),
            ),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Icon(Icons.warning_amber_rounded,
                  color: Colors.amber.shade900, size: 20),
              const SizedBox(width: 10),
              const Expanded(
                child: Text(
                    'Your account is over its credit limit. New orders may not be approved until payment is received.',
                    style: TextStyle(fontSize: 12.5, height: 1.35)),
              ),
            ]),
          )
        : null;

    return LayoutBuilder(builder: (context, c) {
      final wide = c.maxWidth >= 820;
      final hero = _hero(total, limit, overLimit, usage);
      final aging = _aging(buckets, total);
      final recent = _recent.isEmpty
          ? null
          : _card(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  const Expanded(
                      child: Text('Recent orders',
                          style: TextStyle(
                              fontSize: 15, fontWeight: FontWeight.w800))),
                  TextButton(
                      onPressed: widget.onOpenTab == null
                          ? null
                          : () => widget.onOpenTab!('My orders'),
                      child: const Text('See all')),
                ]),
                const SizedBox(height: 6),
                for (final o in _recent)
                  Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: _OrderCard(o: o, expandable: false)),
              ]),
            );
      final quick = Row(children: [
        _quick(Icons.receipt_long_outlined, 'Invoices', 'Invoices'),
        const SizedBox(width: 12),
        _quick(Icons.notifications_outlined, 'Updates', 'Updates'),
        const SizedBox(width: 12),
        _quick(Icons.report_problem_outlined, 'Complaints', 'Complaints'),
      ]);
      final orderBtn = SizedBox(
        height: 54,
        width: double.infinity,
        child: ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            backgroundColor: AppTheme.primary,
            foregroundColor: Colors.white,
            elevation: 0,
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          ),
          icon: const Icon(Icons.add_shopping_cart),
          label: const Text('Place Order',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          onPressed: widget.onPlaceOrder,
        ),
      );

      final body = wide
          ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(flex: 6, child: hero),
                const SizedBox(width: 18),
                Expanded(flex: 5, child: aging),
              ]),
              if (warn != null) ...[const SizedBox(height: 16), warn],
              if (recent != null) ...[const SizedBox(height: 18), recent],
              const SizedBox(height: 18),
              quick,
            ])
          : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              hero,
              if (warn != null) ...[const SizedBox(height: 14), warn],
              const SizedBox(height: 14),
              aging,
              if (recent != null) ...[const SizedBox(height: 14), recent],
              const SizedBox(height: 20),
              orderBtn,
            ]);

      return RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          padding: EdgeInsets.fromLTRB(wide ? 32 : 20, 8, wide ? 32 : 20, 24),
          children: [
            Align(
              alignment: Alignment.topLeft,
              child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 1100),
                  child: body),
            ),
          ],
        ),
      );
    });
  }
}

// ════════════════════════════════════════════════════════════════════
// Profile dialog — the shop's own details
// ════════════════════════════════════════════════════════════════════
class _ProfileDialog extends StatefulWidget {
  const _ProfileDialog();
  @override
  State<_ProfileDialog> createState() => _ProfileDialogState();
}

class _ProfileDialogState extends State<_ProfileDialog> {
  bool _loading = true;
  Map<String, dynamic> _p = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final res = await Supabase.instance.client.rpc('retailer_profile_card');
      if (res is Map && mounted) {
        setState(() {
          _p = Map<String, dynamic>.from(res);
          _loading = false;
        });
        return;
      }
    } catch (_) {}
    if (mounted) setState(() => _loading = false);
  }

  String _limit() {
    final v = double.tryParse('${_p['credit_limit'] ?? ''}');
    if (v == null || v <= 0) return '—';
    return 'Rs ${money(v)}';
  }

  String _v(String key) {
    final s = (_p[key] as String?)?.trim();
    return (s == null || s.isEmpty) ? '—' : s;
  }

  @override
  Widget build(BuildContext context) {
    final rows = <(IconData, String, String)>[
      (Icons.storefront_outlined, 'Business name', _v('business_name')),
      (Icons.tag, 'Code', _v('code')),
      (Icons.person_outline, 'Contact person', _v('contact_person')),
      (Icons.phone_outlined, 'Phone', _v('phone')),
      (Icons.location_on_outlined, 'Address', _v('address')),
      (Icons.credit_card, 'Credit limit', _limit()),
      (Icons.badge_outlined, 'Salesperson', _v('salesperson')),
    ];
    return AlertDialog(
      title: const Text('Profile'),
      content: SizedBox(
        width: 380,
        child: _loading
            ? const SizedBox(
                height: 120, child: Center(child: CircularProgressIndicator()))
            : Column(mainAxisSize: MainAxisSize.min, children: [
                for (final r in rows)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Icon(r.$1, size: 18, color: AppTheme.primary),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(r.$2.toUpperCase(),
                                style: const TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0.4,
                                    color: AppTheme.textSecondary)),
                            const SizedBox(height: 2),
                            Text(r.$3,
                                style: const TextStyle(
                                    fontSize: 14, fontWeight: FontWeight.w600)),
                          ],
                        ),
                      ),
                    ]),
                  ),
              ]),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context), child: const Text('Close')),
      ],
    );
  }
}

// ════════════════════════════════════════════════════════════════════
// Collapsible complaint card with its history trail (web)
// ════════════════════════════════════════════════════════════════════
class _ComplaintCardWeb extends StatefulWidget {
  final Map<String, dynamic> complaint;
  const _ComplaintCardWeb({required this.complaint});
  @override
  State<_ComplaintCardWeb> createState() => _ComplaintCardWebState();
}

class _ComplaintCardWebState extends State<_ComplaintCardWeb> {
  bool _expanded = false;
  bool _loading = false;
  List<Map<String, dynamic>> _events = [];

  Color _statusColor(String s) {
    switch (s.toLowerCase()) {
      case 'resolved':
      case 'closed':
        return Colors.green;
      case 'in_progress':
        return Colors.orange;
      default:
        return AppTheme.primary;
    }
  }

  String _statusLabel(String s) {
    switch (s.toLowerCase()) {
      case 'in_progress':
        return 'In progress';
      case 'resolved':
        return 'Resolved';
      case 'closed':
        return 'Closed';
      default:
        return 'Open';
    }
  }

  Future<void> _toggle() async {
    setState(() => _expanded = !_expanded);
    if (_expanded && _events.isEmpty) {
      setState(() => _loading = true);
      try {
        final res = await Supabase.instance.client.rpc(
            'retailer_complaint_thread',
            params: {'p_complaint_id': widget.complaint['id']});
        final m = res is Map ? Map<String, dynamic>.from(res) : {};
        final ev = (m['events'] as List?) ?? [];
        if (mounted) {
          setState(() {
            _events = [for (final e in ev) Map<String, dynamic>.from(e as Map)];
            _loading = false;
          });
        }
      } catch (_) {
        if (mounted) setState(() => _loading = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.complaint;
    final status = '${c['status'] ?? 'open'}';
    final sc = _statusColor(status);
    final desc = '${c['description'] ?? ''}'.trim();
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppTheme.border),
      ),
      child: Column(children: [
        InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: _toggle,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('${c['subject'] ?? ''}',
                        style: const TextStyle(fontWeight: FontWeight.w700)),
                    if (c['created_at'] != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                            _df.format(
                                DateTime.parse('${c['created_at']}').toLocal()),
                            style: const TextStyle(
                                fontSize: 11, color: AppTheme.textSecondary)),
                      ),
                  ],
                ),
              ),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: sc.withOpacity(0.12),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(_statusLabel(status),
                    style: TextStyle(
                        fontSize: 11, fontWeight: FontWeight.w700, color: sc)),
              ),
              const SizedBox(width: 6),
              Icon(_expanded ? Icons.expand_less : Icons.expand_more,
                  color: AppTheme.textSecondary),
            ]),
          ),
        ),
        if (_expanded) ...[
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (desc.isNotEmpty) ...[
                  Text(desc,
                      style: const TextStyle(fontSize: 13, height: 1.35)),
                  const SizedBox(height: 12),
                ],
                const Text('HISTORY',
                    style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.4,
                        color: AppTheme.textSecondary)),
                const SizedBox(height: 8),
                if (_loading)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 8),
                    child: SizedBox(
                        height: 18,
                        width: 18,
                        child: CircularProgressIndicator(strokeWidth: 2)),
                  )
                else
                  for (var i = 0; i < _events.length; i++)
                    _eventRow(_events[i], i == _events.length - 1),
              ],
            ),
          ),
        ],
      ]),
    );
  }

  Widget _eventRow(Map<String, dynamic> e, bool last) {
    final status = '${e['status'] ?? ''}';
    final sc = _statusColor(status);
    final actor = '${e['actor'] ?? ''}'.trim();
    final note = '${e['note'] ?? ''}'.trim();
    final at = e['at'];
    return IntrinsicHeight(
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Column(children: [
          Container(
              width: 10,
              height: 10,
              margin: const EdgeInsets.only(top: 3),
              decoration: BoxDecoration(color: sc, shape: BoxShape.circle)),
          if (!last)
            Expanded(
                child: Container(
                    width: 2,
                    color: AppTheme.border,
                    margin: const EdgeInsets.symmetric(vertical: 2))),
        ]),
        const SizedBox(width: 10),
        Expanded(
          child: Padding(
            padding: EdgeInsets.only(bottom: last ? 0 : 12),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(_statusLabel(status),
                      style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: sc)),
                  Text(
                    [
                      if (at != null)
                        _df.format(DateTime.parse('$at').toLocal()),
                      if (actor.isNotEmpty) actor,
                    ].join('  •  '),
                    style: const TextStyle(
                        fontSize: 11, color: AppTheme.textSecondary),
                  ),
                  if (note.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Text('Remark: $note',
                          style:
                              const TextStyle(fontSize: 12.5, height: 1.3)),
                    ),
                ]),
          ),
        ),
      ]),
    );
  }
}


/// Prints a Sales Invoice / Sales Return Invoice from the retailer_*_detail
/// payload with the SAME fields the staff screens print (branch, customer
/// details, salesperson, remarks, free-of-cost lines, SO/DO/SRN refs, approval
/// block and footer note), so the retailer's PDF matches the one on the web.
Future<void> _printPortalVoucher(
  Map<String, dynamic> m, {
  required bool isReturn,
  required String? retailerName,
  String? fallbackNumber,
}) async {
  final header = Map<String, dynamic>.from(m['invoice'] as Map);
  final x = Map<String, dynamic>.from((m['extra'] as Map?) ?? const {});
  final cust = Map<String, dynamic>.from((x['customer'] as Map?) ?? const {});
  final orgName = m['org_name'] as String? ?? 'Opstation';
  String? t(dynamic v) {
    final s = (v ?? '').toString().trim();
    return s.isEmpty ? null : s;
  }

  final paid = <VoucherLine>[];
  final foc = <VoucherLine>[];
  for (final e in (m['lines'] as List?) ?? const []) {
    final l = Map<String, dynamic>.from(e as Map);
    if (l['is_foc'] == true) {
      foc.add(VoucherLine(
        product: l['product'] as String? ?? '-',
        sku: l['sku'] as String?,
        uom: l['uom'] as String?,
        qty: (l['qty'] as num?)?.toDouble() ?? 0,
      ));
    } else {
      paid.add(VoucherLine(
        product: l['product'] as String? ?? '-',
        sku: l['sku'] as String?,
        uom: l['uom'] as String?,
        qty: (l['qty'] as num?)?.toDouble() ?? 0,
        unitPrice: (l['unit_price'] as num?)?.toDouble(),
        discountPct: (l['discount'] as num?)?.toDouble(),
        lineTotal: (l['line_total'] as num?)?.toDouble(),
      ));
    }
  }

  final dateStr = header['voucher_date'] != null
      ? DateFormat('d MMM yyyy').format(DateTime.parse('${header['voucher_date']}'))
      : null;
  final refs = <String, String>{
    if (t(x['so_number']) != null) 'SO #': t(x['so_number'])!,
    if (t(x['do_number']) != null) 'DO #': t(x['do_number'])!,
    if (t(x['srn_number']) != null) 'SRN #': t(x['srn_number'])!,
  };

  await VoucherPdf.printVoucher(
    watermark: VoucherPdf.voidMark(header),
    voucherNumber: header['voucher_number'] as String? ?? fallbackNumber ?? '-',
    voucherTypeLabel: isReturn ? 'Sales Return Invoice' : 'Sales Invoice',
    checkedByLabel: isReturn ? null : 'Received By',
    orgName: orgName,
    branchName: t(x['branch_name']),
    date: dateStr,
    customerOrSupplier: t(cust['shop_name']) ?? retailerName,
    customerCode: t(cust['code']),
    customerAddress: t(cust['address']),
    customerContact: t(cust['contact_person']),
    customerPhone: t(cust['phone']),
    salespersonName: t(x['salesperson_name']),
    remarks: t(header['remarks']),
    lines: paid,
    focLines: foc.isEmpty ? null : foc,
    subtotal: (header['subtotal'] as num?)?.toDouble(),
    discountTotal: (header['discount_total'] as num?)?.toDouble(),
    grandTotal: (header['grand_total'] as num?)?.toDouble(),
    preparedBy: header['prepared_by'] as String?,
    createdAt: _stampLabel(header['created_at']),
    footerNote: t(x['footer_note']),
    relatedRefs: refs.isNotEmpty ? refs : null,
    approvedBy: isReturn ? null : t(header['reviewed_by_name']),
    approvedAt: isReturn ? null : _stampLabel(header['reviewed_at']),
    approvedSignatureUrl: isReturn ? null : t(header['reviewer_signature_url']),
    stampUrl: isReturn ? null : t(header['review_stamp_url']),
  );
}


// ════════════════════════════════════════════════════════════════════
// Helpers: PDF timestamp, order status
// ════════════════════════════════════════════════════════════════════
String? _stampLabel(dynamic v) {
  if (v == null) return null;
  try {
    return DateFormat(orgTime('d MMM yyyy HH:mm'))
        .format(DateTime.parse('$v').toLocal());
  } catch (_) {
    return null;
  }
}

({String label, Color color}) _orderStatus(Map<String, dynamic> o) {
  final st = '${o['status'] ?? ''}'.toLowerCase();
  switch (st) {
    case 'submitted':
    case 'pending':
      return (label: 'Awaiting supplier', color: Colors.amber.shade800);
    case 'approved':
    case 'confirmed':
      return (label: 'Accepted', color: AppTheme.success);
    case 'rejected':
    case 'declined':
      return (label: 'Declined', color: AppTheme.danger);
    default:
      return (
        label: st.isEmpty ? '—' : st[0].toUpperCase() + st.substring(1),
        color: AppTheme.textSecondary
      );
  }
}

class _StatusChip extends StatelessWidget {
  final String label;
  final Color color;
  const _StatusChip(this.label, this.color);
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
        decoration: BoxDecoration(
            color: color.withOpacity(0.12),
            borderRadius: BorderRadius.circular(20)),
        child: Text(label,
            style: TextStyle(
                fontSize: 11.5, fontWeight: FontWeight.w700, color: color)),
      );
}

Future<List<Map<String, dynamic>>> _fetchMyOrders() async {
  final res = await Supabase.instance.client.rpc('retailer_my_orders');
  return [
    for (final e in (res as List? ?? const []))
      Map<String, dynamic>.from(e as Map)
  ];
}

class _OrderCard extends StatelessWidget {
  final Map<String, dynamic> o;
  final bool expandable;
  const _OrderCard({required this.o, this.expandable = true});

  @override
  Widget build(BuildContext context) {
    final st = _orderStatus(o);
    final num? total = o['total'] as num?;
    final when = o['submitted_at'] == null
        ? ''
        : DateFormat('d MMM yyyy, h:mm a')
            .format(DateTime.parse('${o['submitted_at']}').toLocal());
    final number = (o['order_number'] as String?)?.trim();
    final items = ((o['items'] as List?) ?? const [])
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
    final reason = (o['reject_reason'] as String?)?.trim() ?? '';
    final header = Row(children: [
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(number != null && number.isNotEmpty ? number : 'Order request',
              style:
                  const TextStyle(fontWeight: FontWeight.w800, fontSize: 14)),
          const SizedBox(height: 2),
          Text('$when  •  ${items.length} item${items.length == 1 ? '' : 's'}',
              style: const TextStyle(
                  fontSize: 12, color: AppTheme.textSecondary)),
        ]),
      ),
      Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
        if (total != null)
          Text('Rs ${money(total)}',
              style:
                  const TextStyle(fontWeight: FontWeight.w800, fontSize: 14)),
        const SizedBox(height: 4),
        _StatusChip(st.label, st.color),
      ]),
    ]);
    final detail = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (reason.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text('Reason: $reason',
              style: TextStyle(fontSize: 12.5, color: AppTheme.danger)),
        ),
      for (final it in items)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(children: [
            Expanded(
                child: Text('${it['product']}',
                    style: const TextStyle(fontSize: 13))),
            Text(
                '${((it['qty'] as num?) ?? 0).toStringAsFixed(0)} × Rs ${money((it['price'] as num?) ?? 0)}',
                style: const TextStyle(
                    fontSize: 12, color: AppTheme.textSecondary)),
          ]),
        ),
    ]);
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppTheme.border),
      ),
      child: expandable
          ? Theme(
              data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                tilePadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                expandedCrossAxisAlignment: CrossAxisAlignment.start,
                title: header,
                children: [detail],
              ),
            )
          : Padding(padding: const EdgeInsets.all(16), child: header),
    );
  }
}

// ════════════════════════════════════════════════════════════════════
// My orders tab
// ════════════════════════════════════════════════════════════════════
class _MyOrdersTab extends ConsumerStatefulWidget {
  const _MyOrdersTab();
  @override
  ConsumerState<_MyOrdersTab> createState() => _MyOrdersTabState();
}

class _MyOrdersTabState extends ConsumerState<_MyOrdersTab> {
  bool _loading = true;
  String? _error;
  List<Map<String, dynamic>> _orders = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final l = await _fetchMyOrders();
      if (!mounted) return;
      setState(() {
        _orders = l;
        _loading = false;
        _error = null;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Could not load your orders';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) return _empty(_error!, Icons.error_outline);
    if (_orders.isEmpty) {
      return _empty('No orders yet.', Icons.shopping_bag_outlined);
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.separated(
        padding: const EdgeInsets.all(20),
        itemCount: _orders.length,
        separatorBuilder: (_, __) => const SizedBox(height: 10),
        itemBuilder: (_, i) => Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 900),
              child: _OrderCard(o: _orders[i])),
        ),
      ),
    );
  }
}

// ════════════════════════════════════════════════════════════════════
// Pay: the supplier's beneficiary accounts
// ════════════════════════════════════════════════════════════════════
Future<void> _showPayDetails(BuildContext context) async {
  await showDialog(
      context: context, builder: (_) => const _PayDetailsDialog());
}

class _PayDetailsDialog extends StatefulWidget {
  const _PayDetailsDialog();
  @override
  State<_PayDetailsDialog> createState() => _PayDetailsDialogState();
}

class _PayDetailsDialogState extends State<_PayDetailsDialog> {
  bool _loading = true;
  List<Map<String, dynamic>> _rows = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final r =
          await Supabase.instance.client.rpc('retailer_org_beneficiaries');
      if (!mounted) return;
      setState(() {
        _rows = [
          for (final e in (r as List? ?? const []))
            Map<String, dynamic>.from(e as Map)
        ];
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Widget _line(BuildContext context, String label, String? value) {
    if (value == null || value.trim().isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(children: [
        SizedBox(
            width: 92,
            child: Text(label,
                style: const TextStyle(
                    fontSize: 12, color: AppTheme.textSecondary))),
        Expanded(
            child: SelectableText(value,
                style: const TextStyle(
                    fontSize: 13.5, fontWeight: FontWeight.w600))),
        IconButton(
          tooltip: 'Copy',
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.copy_outlined, size: 16),
          onPressed: () {
            Clipboard.setData(ClipboardData(text: value));
            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                content: Text('Copied'),
                duration: Duration(seconds: 1),
                behavior: SnackBarBehavior.floating));
          },
        ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Payment details'),
      content: SizedBox(
        width: 440,
        child: _loading
            ? const SizedBox(
                height: 120, child: Center(child: CircularProgressIndicator()))
            : _rows.isEmpty
                ? const Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: Text(
                        'Your supplier has not added payment details yet.',
                        style: TextStyle(color: AppTheme.textSecondary)))
                : SingleChildScrollView(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      for (final r in _rows)
                        Container(
                          width: double.infinity,
                          margin: const EdgeInsets.only(bottom: 10),
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: AppTheme.border)),
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('${r['bank_name']}',
                                    style: const TextStyle(
                                        fontWeight: FontWeight.w800,
                                        fontSize: 15)),
                                const SizedBox(height: 6),
                                _line(context, 'Account title',
                                    r['account_title'] as String?),
                                _line(context, 'Account no.',
                                    r['account_number'] as String?),
                                _line(context, 'IBAN', r['iban'] as String?),
                                _line(context, 'Branch', r['branch'] as String?),
                                if ((r['note'] as String?)?.trim().isNotEmpty ==
                                    true)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 6),
                                    child: Text('${r['note']}',
                                        style: const TextStyle(
                                            fontSize: 12,
                                            color: AppTheme.textSecondary)),
                                  ),
                              ]),
                        ),
                    ]),
                  ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close')),
      ],
    );
  }
}
