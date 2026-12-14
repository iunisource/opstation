import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../auth/providers/auth_controller.dart';
import '../data/count_api.dart';
import '../data/scan_queue.dart';
import 'scan_camera_page.dart';
import 'storekeeper_home_screen.dart' show roundLabel;

/// What the person chose in the count dialog: add [qty] to the total, or make [qty] the total.
class _Answer {
  final bool replace;
  final int qty;
  const _Answer(this.replace, this.qty);
}

final _cartonLabel = RegExp(r'^C-\d{4}-\d{3,}$', caseSensitive: false);

/// Counting (round 1), recount (round 2) and supervisor count (round 3) for one count.
/// Scans are kept on the phone and go up on their own; nothing here needs a connection.
/// Every code is checked against the count first: a wrong item is refused on the spot,
/// and a right one asks how many were counted.
class CountScreen extends ConsumerStatefulWidget {
  final String countId, countNo, kind;
  final int round;
  const CountScreen({super.key, required this.countId, required this.countNo, required this.round, required this.kind});
  @override
  ConsumerState<CountScreen> createState() => _CountScreenState();
}

class _CountScreenState extends ConsumerState<CountScreen> {
  final _code = TextEditingController();
  final _search = TextEditingController();
  final _codeFocus = FocusNode();
  String _msg = '';
  bool _msgOk = true;
  bool _finishing = false;
  bool _checking = false;

  String? get _org => ref.read(authControllerProvider).valueOrNull?.organizationId;

  @override
  void dispose() {
    _code.dispose();
    _search.dispose();
    _codeFocus.dispose();
    super.dispose();
  }

  List<Map<String, dynamic>> _items(ScanQueue q) =>
      q.tasks.where((t) => '${t['count_id']}' == widget.countId && (t['round'] as num).toInt() == widget.round).toList();

  bool _submitted(ScanQueue q) {
    final it = _items(q);
    return it.isNotEmpty && it.every((t) => t['submitted'] == true);
  }

  void _say(String m, bool ok) {
    if (!mounted) return;
    setState(() {
      _msg = m;
      _msgOk = ok;
    });
  }

  static String _n(num v) => v % 1 == 0 ? v.toInt().toString() : v.toString();

  /// Ask for the count. [current] is what this item already has (uploaded + waiting). With a current total the
  /// person chooses Add or Replace; with [edit] they just set the total. Null = cancelled.
  Future<_Answer?> _askCount(BuildContext ctx, String name, {String? note, num current = 0, bool edit = false}) {
    final ctl = TextEditingController(text: edit && current > 0 ? _n(current) : '');
    final again = current > 0 && !edit;
    return showDialog<_Answer>(
      context: ctx,
      barrierDismissible: false,
      builder: (c) => StatefulBuilder(builder: (c, setD) {
        final n = int.tryParse(ctl.text);
        return AlertDialog(
          title: Row(children: [
            Icon(again ? Icons.add_circle_outline : Icons.check_circle, color: again ? const Color(0xFFB45309) : const Color(0xFF15803D)),
            const SizedBox(width: 8),
            Expanded(child: Text(edit ? 'Change the total' : (again ? 'Counted already' : 'Right item'), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700))),
          ]),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(name, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
            if (note != null) Padding(padding: const EdgeInsets.only(top: 4), child: Text(note, style: const TextStyle(color: Color(0xFFB45309)))),
            if (current > 0) Padding(padding: const EdgeInsets.only(top: 6), child: Text('Total so far: ${_n(current)}', style: const TextStyle(fontWeight: FontWeight.w700))),
            const SizedBox(height: 12),
            TextField(
              controller: ctl,
              autofocus: true,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: InputDecoration(
                border: const OutlineInputBorder(),
                labelText: edit ? 'Correct total' : (again ? 'Count found now' : 'How many did you count?'),
              ),
              onChanged: (_) => setD(() {}),
              onSubmitted: (v) {
                final k = int.tryParse(v);
                if (k == null) return;
                if (edit) { Navigator.pop(c, _Answer(true, k)); }
                else if (!again && k > 0) { Navigator.pop(c, _Answer(false, k)); }
              },
            ),
            if (again && n != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text('Add: total becomes ${_n(current + n)}.   Replace: total becomes $n.', style: const TextStyle(fontSize: 12.5, color: Colors.black54)),
              ),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
            if (edit)
              FilledButton(onPressed: n == null ? null : () => Navigator.pop(c, _Answer(true, n)), child: const Text('Save total'))
            else if (again) ...[
              OutlinedButton(onPressed: n == null ? null : () => Navigator.pop(c, _Answer(true, n)), child: const Text('Replace')),
              FilledButton(onPressed: (n == null || n <= 0) ? null : () => Navigator.pop(c, _Answer(false, n)), child: const Text('Add')),
            ] else
              FilledButton(onPressed: (n == null || n <= 0) ? null : () => Navigator.pop(c, _Answer(false, n)), child: const Text('Add')),
          ],
        );
      }),
    );
  }

  /// Put an answer on the queue. Add = qty on top of the total. Replace = a correcting entry so the total becomes qty.
  /// Returns the text to show, or null when nothing needed to change.
  Future<String?> _apply(ScanQueue q, _Answer a, String name, String? pid, {String? code}) async {
    final current = pid == null ? 0 : q.totalQty(widget.countId, widget.round, pid);
    if (!a.replace) {
      await q.add(QueuedScan(
        uuid: newScanId(), countId: widget.countId, countNo: widget.countNo, round: widget.round,
        kind: (code != null && code.isNotEmpty) ? 'barcode' : 'product',
        value: (code != null && code.isNotEmpty) ? code : (pid ?? ''), qty: a.qty, at: DateTime.now(), label: name, productId: pid,
      ));
      return '$name  +${a.qty}  (total ${_n(current + a.qty)})';
    }
    final delta = a.qty - current;
    final neverCounted = pid != null && current == 0 && q.serverQty(widget.countId, widget.round, pid) == 0 && q.pendingQty(widget.countId, widget.round, pid) == 0;
    if (delta == 0 && !neverCounted) return null;
    await q.add(QueuedScan(
      uuid: newScanId(), countId: widget.countId, countNo: widget.countNo, round: widget.round, kind: 'product',
      value: pid ?? '', qty: delta, at: DateTime.now(), label: '$name (set to ${a.qty})', productId: pid,
    ));
    return '$name  total ${a.qty}';
  }

  /// One code from the camera, the keyboard or a hardware scanner. Wrong item: refused with the reason.
  /// Right item: asks the count, then keeps it. [ctx] is where the question appears.
  Future<ScanReply> _handle(BuildContext ctx, String raw) async {
    final code = raw.trim();
    if (code.isEmpty) return const ScanReply(false, 'Nothing to add');
    final q = ref.read(scanQueueProvider);
    if (_submitted(q)) return const ScanReply(false, 'You already submitted this count');
    final items = _items(q);

    // Carton label: the label knows the product and the pieces, so the count is not asked.
    if (_cartonLabel.hasMatch(code)) {
      final no = code.toUpperCase();
      if (q.cartonCounted(widget.countId, widget.round, no) ||
          q.pendingFor(widget.countId, widget.round).any((s) => s.kind == 'carton' && s.value == no)) {
        return ScanReply(false, '$no is already counted');
      }
      String label = 'Carton $no';
      String? pid;
      num pieces = 1;
      final org = _org;
      if (org != null) {
        try {
          final rows = await CountApi.cartonLabels(org, [no]).timeout(const Duration(seconds: 4));
          if (rows.isEmpty) return ScanReply(false, 'Wrong: carton label $no is not known');
          final r = rows.first;
          final status = '${r['status']}';
          if (status == 'opened') return ScanReply(false, '$no is opened. Count its pieces loose');
          if (status != 'in_stock') return ScanReply(false, '$no is $status, not in stock');
          pid = '${r['product_id']}';
          pieces = (r['qty'] as num?) ?? 1;
          label = '${r['product']}: carton of ${_n(pieces)}';
          if ((widget.round > 1 || widget.kind == 'quick') && !items.any((t) => '${t['product_id']}' == pid)) {
            return ScanReply(false, 'Wrong item: ${r['product']} is not on this count');
          }
        } catch (_) {
          label = 'Carton $no (checked when uploaded)';
        }
      }
      await q.add(QueuedScan(
        uuid: newScanId(), countId: widget.countId, countNo: widget.countNo, round: widget.round, kind: 'carton',
        value: no, qty: pieces, at: DateTime.now(), label: label, productId: pid,
      ));
      return ScanReply(true, 'Right item. $label added');
    }

    final hit = items.where((t) => '${t['barcode'] ?? ''}' == code).toList();
    String name;
    String? pid;
    String? note;
    if (hit.isNotEmpty) {
      name = '${hit.first['name']}';
      pid = '${hit.first['product_id']}';
    } else if (widget.round == 1 && (widget.kind == 'full' || widget.kind == 'spot')) {
      // A full count may add an item that is not on the list yet, but only a real item.
      final org = _org;
      if (org == null) return const ScanReply(false, 'Not signed in');
      try {
        final rows = await CountApi.findProduct(org, code).timeout(const Duration(seconds: 6));
        final exact = rows.where((r) => '${r['barcode'] ?? ''}' == code).toList();
        if (exact.isEmpty) return ScanReply(false, 'Wrong: $code is not an item in the system');
        name = '${exact.first['name']}';
        pid = '${exact.first['id']}';
        note = 'Not on the list yet. It will be added to this count.';
      } catch (_) {
        return ScanReply(false, '$code is not on this count list, and it cannot be checked without a connection');
      }
    } else {
      return ScanReply(false, 'Wrong item: $code is not on this ${widget.round > 1 ? 'recount' : 'count'}');
    }

    if (!ctx.mounted) return const ScanReply(false, 'Cancelled');
    final ans = await _askCount(ctx, name, note: note, current: pid == null ? 0 : q.totalQty(widget.countId, widget.round, pid));
    if (ans == null) return const ScanReply(false, 'Not added');
    final msg = await _apply(q, ans, name, pid, code: code);
    return ScanReply(true, msg ?? '$name  total unchanged');
  }

  Future<void> _submitTyped() async {
    if (_checking) return;
    setState(() => _checking = true);
    final r = await _handle(context, _code.text);
    scanBeep(r.ok);
    _say(r.message, r.ok);
    if (r.ok) _code.clear();
    if (mounted) {
      setState(() => _checking = false);
      _codeFocus.requestFocus();
    }
  }

  Future<void> _openCamera() async {
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ScanCameraPage(
        title: '${widget.countNo} · ${roundLabel(widget.round)}',
        onCode: (ctx, c) async {
          final r = await _handle(ctx, c);
          _say(r.message, r.ok);
          return r;
        },
      ),
    ));
  }

  /// Tap an item to count it by hand, or to correct its total (until the count is submitted).
  Future<void> _countItem(Map<String, dynamic> t) async {
    final q = ref.read(scanQueueProvider);
    if (_submitted(q)) return;
    final pid = '${t['product_id']}';
    final current = q.totalQty(widget.countId, widget.round, pid);
    final counted = t['counted'] == true || q.pendingQty(widget.countId, widget.round, pid) != 0;
    final ans = await _askCount(context, '${t['name']}', current: current, edit: counted);
    if (ans == null) return;
    final msg = await _apply(q, ans, '${t['name']}', pid);
    scanBeep(true);
    if (msg != null) _say(msg, true);
  }

  Future<void> _finish() async {
    final q = ref.read(scanQueueProvider);
    final submitted = _submitted(q);
    if (!submitted) {
      final go = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(widget.round == 1 ? 'Submit this count?' : 'Submit this recount?'),
          content: const Text('After you submit, you cannot add to it or change it.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Keep counting')),
            FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Submit')),
          ],
        ),
      );
      if (go != true) return;
    }
    setState(() => _finishing = true);
    try {
      await q.flush();
      if (q.pendingFor(widget.countId, widget.round).isNotEmpty) {
        _say('Your counts are still on this phone. Submit once they have uploaded (connect to the internet).', false);
        return;
      }
      if (!submitted) {
        if (widget.round == 1) {
          try {
            await CountApi.closeCounting(widget.countId).timeout(const Duration(seconds: 30));
          } catch (e) {
            final msg = e.toString();
            if (msg.contains('not counted yet')) {
              if (!mounted) return;
              final leave = await showDialog<bool>(
                context: context,
                builder: (c) => AlertDialog(
                  title: const Text('Some items are not counted'),
                  content: const Text('Leave the uncounted items out of this count and submit?'),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Keep counting')),
                    FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Leave them out')),
                  ],
                ),
              );
              if (leave != true) return;
              await CountApi.closeCounting(widget.countId, dropUncounted: true).timeout(const Duration(seconds: 30));
            } else if (!msg.contains('already closed')) {
              rethrow;
            }
          }
        }
        await CountApi.submitRound(widget.countId, widget.round).timeout(const Duration(seconds: 30));
        await q.markSubmitted(widget.countId, widget.round);
      }
      if (widget.round > 1) {
        final r = await CountApi.submitRecount(widget.countId, widget.round).timeout(const Duration(seconds: 30));
        final sup = (r['to_supervisor'] as num?)?.toInt() ?? 0;
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Recount sent.${sup > 0 ? ' $sup items go to a supervisor.' : ''}')));
      } else {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Count submitted. Differences will be recounted by someone else.')));
      }
      final org = _org;
      if (org != null) await q.refreshTasks(org);
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      _say(_clean(e), false);
    } finally {
      if (mounted) setState(() => _finishing = false);
    }
  }

  String _clean(Object e) {
    final s = e.toString();
    final m = RegExp(r'message: ([^,}]+)').firstMatch(s);
    return m != null ? m.group(1)! : 'Could not finish. Check your connection and try again.';
  }

  @override
  Widget build(BuildContext context) {
    final q = ref.watch(scanQueueProvider);
    final items = _items(q);
    final submitted = _submitted(q);
    final pend = q.pendingFor(widget.countId, widget.round);
    final f = _search.text.trim().toLowerCase();
    final shown = f.isEmpty
        ? items
        : items.where((t) => '${t['name']}'.toLowerCase().contains(f) || '${t['barcode'] ?? ''}'.toLowerCase().contains(f)).toList();
    final doneN = items.where((t) => t['counted'] == true || q.pendingQty(widget.countId, widget.round, '${t['product_id']}') != 0).length;

    return Scaffold(
      appBar: AppBar(
        title: Text('${widget.countNo} · ${roundLabel(widget.round)}', style: const TextStyle(fontWeight: FontWeight.w700)),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Icon(q.pending == 0 ? Icons.cloud_done_outlined : (q.online ? Icons.cloud_upload_outlined : Icons.cloud_off_outlined),
                color: q.pending == 0 ? Colors.green : Colors.orange),
          ),
        ],
      ),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
          child: Column(children: [
            if (submitted)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(color: const Color(0xFFDCFCE7), borderRadius: BorderRadius.circular(10)),
                child: Row(children: const [
                  Icon(Icons.lock_outline, color: Color(0xFF166534)),
                  SizedBox(width: 10),
                  Expanded(child: Text('You submitted this. It cannot be changed. Ask an admin to reopen it if something is wrong.', style: TextStyle(color: Color(0xFF166534), fontWeight: FontWeight.w600))),
                ]),
              )
            else ...[
              Row(children: [
                Expanded(
                  child: TextField(
                    controller: _code,
                    focusNode: _codeFocus,
                    textInputAction: TextInputAction.done,
                    decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), labelText: 'Scan or type a barcode / carton label', prefixIcon: Icon(Icons.qr_code_2)),
                    onSubmitted: (_) => _submitTyped(),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(onPressed: _checking ? null : _submitTyped, style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 18)), child: const Text('Check')),
              ]),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _openCamera,
                  icon: const Icon(Icons.photo_camera_outlined),
                  label: const Text('Scan with camera'),
                  style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
                ),
              ),
            ],
            if (_msg.isNotEmpty && !submitted)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(top: 8),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(color: _msgOk ? const Color(0xFFDCFCE7) : const Color(0xFFFEE2E2), borderRadius: BorderRadius.circular(8)),
                child: Text(_msg, style: TextStyle(color: _msgOk ? const Color(0xFF166534) : const Color(0xFFB91C1C), fontWeight: FontWeight.w600)),
              ),
            const SizedBox(height: 8),
            TextField(
              controller: _search,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(isDense: true, border: const OutlineInputBorder(), hintText: 'Find an item in this list ($doneN of ${items.length} done)', prefixIcon: const Icon(Icons.search)),
            ),
          ]),
        ),
        Expanded(
          child: ListView(padding: const EdgeInsets.only(bottom: 12), children: [
            if (shown.isEmpty) const Padding(padding: EdgeInsets.all(30), child: Center(child: Text('No items', style: TextStyle(color: Colors.black54)))),
            for (final t in shown) _itemTile(q, t, submitted),
            if (pend.isNotEmpty && !submitted) ...[
              const Padding(padding: EdgeInsets.fromLTRB(16, 14, 16, 4), child: Text('Waiting to upload', style: TextStyle(fontWeight: FontWeight.w700))),
              for (final s in pend.reversed.take(12))
                ListTile(
                  dense: true,
                  leading: Icon(s.kind == 'carton' ? Icons.inventory_2_outlined : Icons.qr_code_2, size: 20),
                  title: Text(s.label, maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text(s.kind == 'carton' ? s.value : (s.qty < 0 ? _n(s.qty) : '+${_n(s.qty)}')),
                  trailing: TextButton(onPressed: () => q.undo(s.uuid), child: const Text('Undo')),
                ),
            ],
          ]),
        ),
        if (!submitted || widget.round > 1)
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: _finishing ? null : _finish,
                  style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
                  child: _finishing
                      ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : Text(widget.round == 1 ? 'Submit count' : (submitted ? 'Send recount again' : 'Submit recount')),
                ),
              ),
            ),
          ),
      ]),
    );
  }

  Widget _itemTile(ScanQueue q, Map<String, dynamic> t, bool submitted) {
    final pid = '${t['product_id']}';
    final waiting = q.pendingQty(widget.countId, widget.round, pid);
    final counted = t['counted'] == true;
    final total = q.totalQty(widget.countId, widget.round, pid);
    Widget chip;
    if (waiting != 0) {
      chip = _chip('Total ${_n(total)}  (not uploaded)', const Color(0xFFFEF3C7), const Color(0xFF92400E));
    } else if (counted) {
      chip = _chip('Total ${_n(total)}', const Color(0xFFDCFCE7), const Color(0xFF166534));
    } else {
      chip = _chip('Not counted', const Color(0xFFF1F5F9), const Color(0xFF475569));
    }
    return ListTile(
      title: Text('${t['name']}', maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text([if ((t['barcode'] ?? '') != '') '${t['barcode']}', if ((t['zone'] ?? '') != '') 'Zone ${t['zone']}'].join('  ·  ')),
      trailing: chip,
      onTap: submitted ? null : () => _countItem(t),
    );
  }

  Widget _chip(String s, Color bg, Color fg) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(999)),
        child: Text(s, style: TextStyle(color: fg, fontSize: 12, fontWeight: FontWeight.w700)),
      );
}
