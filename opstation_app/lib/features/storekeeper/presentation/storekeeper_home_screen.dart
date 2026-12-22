import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/audio/alarm_sound.dart';
import '../../../core/services/notification_service.dart';
import '../../auth/providers/auth_controller.dart';
import '../data/count_api.dart';
import '../data/scan_queue.dart';
import 'count_screen.dart';

/// The Storekeeper's whole app: what to count, a recount queue, a label check, and what is waiting to upload.
class StorekeeperHomeScreen extends ConsumerStatefulWidget {
  const StorekeeperHomeScreen({super.key});
  @override
  ConsumerState<StorekeeperHomeScreen> createState() => _StorekeeperHomeScreenState();
}

class _StorekeeperHomeScreenState extends ConsumerState<StorekeeperHomeScreen> with WidgetsBindingObserver {
  Map<String, dynamic>? _role;
  Map<String, dynamic>? _acc; // accuracy score; null until loaded (or on an older database)
  bool _loading = true;
  Timer? _poll;
  bool _inForeground = true;
  Set<String>? _knownTasks; // count+round pairs seen so far; null until the first load


  String? get _org => ref.read(authControllerProvider).valueOrNull?.organizationId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
    NotificationService.countAssignedTick.addListener(_onCountAssigned);
    // Check for new / cancelled counts by itself every 20 s while the app is open,
    // so nothing depends on a pull-down or on the push arriving.
    _poll = Timer.periodic(const Duration(seconds: 20), (_) => _quickRefresh());
  }

  Set<String> _taskKeys() => {
        for (final t in ref.read(scanQueueProvider).tasks) '${t['count_id']}|${t['round']}',
      };

  /// After the task list is refreshed: ring when a count appeared that was not there before.
  void _checkForNewCounts() {
    final now = _taskKeys();
    final before = _knownTasks;
    _knownTasks = now;
    if (before == null) return; // first load: nothing is "new"
    if (now.difference(before).isNotEmpty) {
      AlarmSound.instance.playLong(seconds: 5);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('New stock count to do')));
      }
    }
  }

  Future<void> _quickRefresh() async {
    final org = _org;
    if (!mounted || org == null || !_inForeground) return;
    try {
      await ref.read(scanQueueProvider).refreshTasks(org);
      _checkForNewCounts();
    } catch (_) {}
  }

  void _onCountAssigned() {
    if (mounted) _load();
  }

  @override
  void dispose() {
    _poll?.cancel();
    NotificationService.countAssignedTick.removeListener(_onCountAssigned);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    _inForeground = s == AppLifecycleState.resumed;
    if (s == AppLifecycleState.resumed) {
      ref.read(scanQueueProvider).flush();
      _load();
    }
  }

  Future<void> _load() async {
    final org = _org;
    if (org == null) return;
    final q = ref.read(scanQueueProvider);
    await q.flush(); // anything waiting goes first, so the list below is up to date
    try {
      final r = await CountApi.myRole(org).timeout(const Duration(seconds: 15));
      if (mounted) setState(() => _role = r);
    } catch (_) {}
    try {
      final a = await CountApi.myAccuracy(org).timeout(const Duration(seconds: 10));
      if (mounted) setState(() => _acc = a);
    } catch (_) {} // offline or older database: keep what is shown, or nothing
    await q.refreshTasks(org);
    _checkForNewCounts();
    if (mounted) setState(() => _loading = false);
  }

  /// Group the item rows into one card per count + round.
  List<_Group> _groups(List<Map<String, dynamic>> tasks) {
    final m = <String, _Group>{};
    for (final t in tasks) {
      final key = '${t['count_id']}|${t['round']}';
      final g = m.putIfAbsent(key, () => _Group('${t['count_id']}', '${t['count_no']}', '${t['kind']}', (t['round'] as num).toInt()));
      g.items.add(t);
    }
    return m.values.toList();
  }

  @override
  Widget build(BuildContext context) {
    final user = ref.watch(authControllerProvider).valueOrNull;
    final q = ref.watch(scanQueueProvider);
    final groups = _groups(q.tasks);
    final practice = _role != null && _role!['live'] == false;
    final notKeeper = _role != null && _role!['storekeeper'] != true;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Stock counting', style: TextStyle(fontWeight: FontWeight.w700)),
        actions: [
          IconButton(icon: const Icon(Icons.logout, size: 20), tooltip: 'Sign out', onPressed: () => _signOut(q)),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(padding: const EdgeInsets.all(14), children: [
          Text('Hi ${user?.name.split(' ').first ?? ''}', style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
          const SizedBox(height: 10),
          _UploadChip(q: q),
          if (practice)
            _Banner(Icons.school_outlined, 'Practice mode. Counts made now are for practice and do not change stock.', const Color(0xFFEFF6FF), const Color(0xFF1D4ED8)),
          if (notKeeper)
            _Banner(Icons.lock_outline, 'This login is not set up as a Storekeeper.', const Color(0xFFFEF2F2), const Color(0xFFB91C1C)),
          if (q.problems.isNotEmpty) _ProblemsCard(q: q),
          if (_acc != null && _acc!['enabled'] == true && !notKeeper) _ScoreCard(acc: _acc!),
          const SizedBox(height: 14),
          Text('To count', style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
          if (q.tasksFromCache && q.tasksAt != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text('Saved list from ${_ago(q.tasksAt!)}. Pull down to refresh when you have a connection.',
                  style: const TextStyle(fontSize: 12, color: Colors.black54)),
            ),
          const SizedBox(height: 8),
          if (_loading && groups.isEmpty)
            const Padding(padding: EdgeInsets.all(30), child: Center(child: CircularProgressIndicator()))
          else if (groups.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 30),
              child: Center(child: Text('Nothing to count right now.', style: TextStyle(color: Colors.black54))),
            )
          else
            for (final g in groups) _GroupCard(g: g, q: q, onOpen: () => _open(g)),
        ]),
      ),
    );
  }

  Future<void> _open(_Group g) async {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => CountScreen(countId: g.countId, countNo: g.countNo, round: g.round, kind: g.kind)));
    if (mounted) _load();
  }

  Future<void> _signOut(ScanQueue q) async {
    if (q.pending > 0) {
      final go = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Counts not uploaded'),
          content: Text('${q.pending} counts are still on this phone. If you sign out they stay here and go up when this login signs in again.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Stay')),
            FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Sign out')),
          ],
        ),
      );
      if (go != true) return;
    }
    await ref.read(authControllerProvider.notifier).signOut();
  }

  static String _ago(DateTime t) {
    final d = DateTime.now().difference(t);
    if (d.inMinutes < 1) return 'just now';
    if (d.inHours < 1) return '${d.inMinutes} min ago';
    if (d.inDays < 1) return '${d.inHours} h ago';
    return '${d.inDays} d ago';
  }
}

class _Group {
  final String countId, countNo, kind;
  final int round;
  final List<Map<String, dynamic>> items = [];
  _Group(this.countId, this.countNo, this.kind, this.round);
}

String roundLabel(int r) => r == 1 ? 'Count' : (r == 2 ? 'Recount' : 'Supervisor count');

class _GroupCard extends StatelessWidget {
  final _Group g;
  final ScanQueue q;
  final VoidCallback onOpen;
  const _GroupCard({required this.g, required this.q, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final done = g.items.where((t) => t['counted'] == true).length;
    final waiting = q.pendingFor(g.countId, g.round).length;
    final recount = g.round > 1;
    final submitted = g.items.every((t) => t['submitted'] == true);
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: InkWell(
        onTap: onOpen,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(children: [
            CircleAvatar(
              backgroundColor: recount ? const Color(0xFFFEF3C7) : const Color(0xFFDCFCE7),
              child: Icon(recount ? Icons.replay : Icons.inventory_2_outlined, color: recount ? const Color(0xFF92400E) : const Color(0xFF166534)),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('${g.countNo}  ·  ${roundLabel(g.round)}', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                const SizedBox(height: 2),
                Text(submitted ? 'Submitted · ${g.items.length} items' : '${g.items.length} items · $done counted${waiting > 0 ? ' · $waiting waiting to upload' : ''}',
                    style: const TextStyle(color: Colors.black54)),
              ]),
            ),
            const Icon(Icons.chevron_right),
          ]),
        ),
      ),
    );
  }
}

class _UploadChip extends StatelessWidget {
  final ScanQueue q;
  const _UploadChip({required this.q});
  @override
  Widget build(BuildContext context) {
    final waiting = q.pending;
    final Color bg;
    final String text;
    final IconData icon;
    if (waiting == 0) {
      bg = const Color(0xFFDCFCE7); text = q.online ? 'Everything is uploaded' : 'Offline. Nothing waiting'; icon = Icons.cloud_done_outlined;
    } else if (!q.online) {
      bg = const Color(0xFFFEF3C7); text = '$waiting counts saved on this phone. They go up when you are back online.'; icon = Icons.cloud_off_outlined;
    } else {
      bg = const Color(0xFFFEF3C7); text = q.flushing ? 'Uploading $waiting counts...' : '$waiting counts waiting to upload'; icon = Icons.cloud_upload_outlined;
    }
    return InkWell(
      onTap: waiting > 0 ? q.flush : null,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(10)),
        child: Row(children: [
          Icon(icon, size: 20),
          const SizedBox(width: 10),
          Expanded(child: Text(q.lastError != null && waiting > 0 ? q.lastError! : text, style: const TextStyle(fontWeight: FontWeight.w600))),
          if (waiting > 0 && !q.flushing) const Text('Try now', style: TextStyle(fontWeight: FontWeight.w700)),
        ]),
      ),
    );
  }
}

class _Banner extends StatelessWidget {
  final IconData icon;
  final String text;
  final Color bg, fg;
  const _Banner(this.icon, this.text, this.bg, this.fg);
  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(top: 10),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(10)),
        child: Row(children: [
          Icon(icon, color: fg, size: 20),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: TextStyle(color: fg, fontWeight: FontWeight.w600))),
        ]),
      );
}

class _ProblemsCard extends StatelessWidget {
  final ScanQueue q;
  const _ProblemsCard({required this.q});
  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: const Color(0xFFFEF2F2), borderRadius: BorderRadius.circular(10), border: Border.all(color: const Color(0xFFFCA5A5))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Icon(Icons.error_outline, color: Color(0xFFB91C1C), size: 20),
          const SizedBox(width: 8),
          Expanded(child: Text('${q.problems.length} counts were not accepted', style: const TextStyle(fontWeight: FontWeight.w700, color: Color(0xFFB91C1C)))),
          TextButton(onPressed: q.dismissProblems, child: const Text('Clear')),
        ]),
        for (final p in q.problems.take(6))
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('${p.countNo.isEmpty ? '' : '${p.countNo}: '}${p.label.isEmpty ? '' : '${p.label}. '}${p.message}', style: const TextStyle(fontSize: 13)),
          ),
        if (q.problems.length > 6) Text('and ${q.problems.length - 6} more', style: const TextStyle(fontSize: 12, color: Colors.black54)),
      ]),
    );
  }
}


/// Counting accuracy: one ring, one word, one line. No history on purpose.
class _ScoreCard extends StatelessWidget {
  final Map<String, dynamic> acc;
  const _ScoreCard({required this.acc});

  @override
  Widget build(BuildContext context) {
    final score = (acc['score'] as num?)?.toDouble();
    final counts = (acc['counts'] as num?)?.toInt() ?? 0;
    final String word;
    final Color ring;
    if (score == null) {
      word = 'Not scored yet'; ring = const Color(0xFF6D7BC2);
    } else if (score >= 95) {
      word = 'Excellent'; ring = const Color(0xFF4ADE80);
    } else if (score >= 85) {
      word = 'Good'; ring = const Color(0xFF86EFAC);
    } else if (score >= 70) {
      word = 'Getting there'; ring = const Color(0xFFFCD34D);
    } else {
      word = 'Needs care'; ring = const Color(0xFFFCA5A5);
    }
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(color: const Color(0xFF1E2A5A), borderRadius: BorderRadius.circular(18)),
      child: Row(children: [
        SizedBox(
          width: 92, height: 92,
          child: Stack(alignment: Alignment.center, children: [
            SizedBox(
              width: 92, height: 92,
              child: CircularProgressIndicator(
                value: score == null ? 0 : (score / 100).clamp(0.0, 1.0).toDouble(),
                strokeWidth: 10,
                strokeCap: StrokeCap.round,
                backgroundColor: const Color(0xFF3B4A85),
                valueColor: AlwaysStoppedAnimation(ring),
              ),
            ),
            Text(score == null ? '--' : '${score.round()}%', style: const TextStyle(color: Colors.white, fontSize: 26, fontWeight: FontWeight.w800)),
          ]),
        ),
        const SizedBox(width: 16),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Your counting accuracy', style: TextStyle(color: Color(0xFFC7D2FE), fontWeight: FontWeight.w600, fontSize: 13)),
            const SizedBox(height: 4),
            Text(word, style: const TextStyle(color: Colors.white, fontSize: 19, fontWeight: FontWeight.w800)),
            const SizedBox(height: 4),
            Text(
              score == null
                  ? 'Your score appears after a count you did is reviewed.'
                  : 'From your last $counts reviewed count${counts == 1 ? '' : 's'}.',
              style: const TextStyle(color: Color(0xFFC7D2FE), fontSize: 12),
            ),
          ]),
        ),
      ]),
    );
  }
}
