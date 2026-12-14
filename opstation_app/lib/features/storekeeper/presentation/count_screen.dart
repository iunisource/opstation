import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../auth/providers/auth_controller.dart';
import '../data/count_api.dart';
import '../data/scan_queue.dart';
import 'scan_camera_page.dart';
import 'storekeeper_home_screen.dart' show roundLabel;

final _cartonLabel = RegExp(r'^C-\d{4}-\d{3,}$', caseSensitive: false);

/// Counting (round 1), recount (round 2) and supervisor count (round 3) for one count.
/// Scans are kept on the phone and go up on their own; nothing here needs a connection.
class CountScreen extends ConsumerStatefulWidget {
  final String countId, countNo, kind;
  final int round;
  const CountScreen({super.key, required this.countId, required this.countNo, required this.round, required this.kind});
  @override
  ConsumerState<CountScreen> createState() => _CountScreenState();
}

class _CountScreenState extends ConsumerState<CountScreen> {
  final _code = TextEditingController();
  final _qty = TextEditingController(text: '1');
  final _search = TextEditingController();
  final _codeFocus = FocusNode();
  String _msg = '';
  bool _msgOk = true;
  bool _finishing = false;

  String? get _org => ref.read(authControllerProvider).valueOrNull?.organizationId;

  @override
  void dispose() {
    _code.dispose();
    _qty.dispose();
    _search.dispose();
    _codeFocus.dispose();
    super.dispose();
  }

  List<Map<String, dynamic>> _items(ScanQueue q) =>
      q.tasks.where((t) => '${t['count_id']}' == widget.countId && (t['round'] as num).toInt() == widget.round).toList();

  void _say(String m, bool ok) {
    if (!mounted) return;
    setState(() { _msg = m; _msgOk = ok; });
  }

  /// One code from the camera, the keyboard or a hardware scanner.
  Future<ScanReply> _handle(String raw, int qty) async {
    final code = raw.trim();
    if (code.isEmpty) return const ScanReply(false, 'Nothing to add');
    final q = ref.read(scanQueueProvider);
    final items = _items(q);
    final isCarton = _cartonLabel.hasMatch(code);

    if (isCarton) {
      final no = code.toUpperCase();
      if (q.pendingFor(widget.countId, widget.round).any((s) => s.kind == 'carton' && s.value == no)) {
        return ScanReply(false, '$no is already counted');
      }
      String label = 'Carton $no';
      String? pid;
      num pieces = 1;
      final org = _org;
      if (org != null) {
        try {
          final rows = await CountApi.cartonLabels(org, [no]).timeout(const Duration(seconds: 4));
          if (rows.isEmpty) return ScanReply(false, 'Carton label $no is not known');
          final r = rows.first;
          final status = '${r['status']}';
          if (status == 'opened') return ScanReply(false, '$no is opened. Count its pieces loose');
          if (status != 'in_stock') return ScanReply(false, '$no is $status, not in stock');
          pid = '${r['product_id']}';
          pieces = (r['qty'] as num?) ?? 1;
          label = '${r['product']}: carton of ${_n(pieces)}';
          if (widget.round > 1 && !items.any((t) => '${t['product_id']}' == pid)) {
            return ScanReply(false, '${r['product']} is not on this recount');
          }
        } catch (_) {
          // No connection: keep it, the server checks the label when it uploads.
          label = 'Carton $no (checked when uploaded)';
        }
      }
      await q.add(QueuedScan(
        uuid: newScanId(), countId: widget.countId, countNo: widget.countNo, round: widget.round, kind: 'carton',
        value: no, qty: pieces, at: DateTime.now(), label: label, productId: pid,
      ));
      return ScanReply(true, label);
    }

    final hit = items.where((t) => '${t['barcode'] ?? ''}' == code).toList();
    final name = hit.isNotEmpty ? '${hit.first['name']}' : code;
    if (widget.round > 1 && hit.isEmpty) {
      // A recount is only for the items it lists. Pack barcodes are resolved by the server, so only refuse when we are sure.
      return ScanReply(false, '$code is not on this recount list');
    }
    await q.add(QueuedScan(
      uuid: newScanId(), countId: widget.countId, countNo: widget.countNo, round: widget.round, kind: 'barcode',
      value: code, qty: qty, at: DateTime.now(), label: name, productId: hit.isNotEmpty ? '${hit.first['product_id']}' : null,
    ));
    return ScanReply(true, '$name  +$qty');
  }

  Future<void> _submitTyped() async {
    final qty = int.tryParse(_qty.text.trim()) ?? 1;
    final r = await _handle(_code.text, qty < 1 ? 1 : qty);
    scanBeep(r.ok);
    _say(r.message, r.ok);
    if (r.ok) _code.clear();
    _codeFocus.requestFocus();
  }

  Future<void> _openCamera() async {
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ScanCameraPage(
        title: '${widget.countNo} · ${roundLabel(widget.round)}',
        onCode: (c, qty) async {
          final r = await _handle(c, qty);
          _say(r.message, r.ok);
          return r;
        },
      ),
    ));
  }

  Future<void> _countItem(Map<String, dynamic> t) async {
    final ctl = TextEditingController();
    final pid = '${t['product_id']}';
    final q = ref.read(scanQueueProvider);
    final qty = await showDialog<int>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('${t['name']}'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('How many did you count?${widget.round == 1 ? ' Add to what you already scanned.' : ''}', style: const TextStyle(color: Colors.black54)),
          const SizedBox(height: 10),
          TextField(
            controller: ctl, autofocus: true, keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: const InputDecoration(border: OutlineInputBorder(), labelText: 'Quantity'),
            onSubmitted: (v) => Navigator.pop(c, int.tryParse(v)),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, int.tryParse(ctl.text)), child: const Text('Add')),
        ],
      ),
    );
    if (qty == null || qty < 1) return;
    await q.add(QueuedScan(
      uuid: newScanId(), countId: widget.countId, countNo: widget.countNo, round: widget.round, kind: 'product',
      value: pid, qty: qty, at: DateTime.now(), label: '${t['name']}', productId: pid,
    ));
    scanBeep(true);
    _say('${t['name']}  +$qty', true);
  }

  Future<void> _finish() async {
    final q = ref.read(scanQueueProvider);
    setState(() => _finishing = true);
    try {
      await q.flush();
      if (q.pendingFor(widget.countId, widget.round).isNotEmpty) {
        _say('Your counts are still on this phone. Finish once they have uploaded (connect to the internet).', false);
        return;
      }
      if (widget.round > 1) {
        final r = await CountApi.submitRecount(widget.countId, widget.round).timeout(const Duration(seconds: 30));
        final sup = (r['to_supervisor'] as num?)?.toInt() ?? 0;
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('Recount sent.${sup > 0 ? ' $sup items go to a supervisor.' : ''}')));
      } else {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Counts uploaded.')));
      }
      final org = _org;
      if (org != null) await q.refreshTasks(org);
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      _say(e is Exception || e is Error ? _clean(e) : 'Could not finish. Try again.', false);
    } finally {
      if (mounted) setState(() => _finishing = false);
    }
  }

  String _clean(Object e) {
    final s = e.toString();
    final m = RegExp(r'message: ([^,}]+)').firstMatch(s);
    return m != null ? m.group(1)! : 'Could not finish. Check your connection and try again.';
  }

  static String _n(num v) => v % 1 == 0 ? v.toInt().toString() : v.toString();

  @override
  Widget build(BuildContext context) {
    final q = ref.watch(scanQueueProvider);
    final items = _items(q);
    final pend = q.pendingFor(widget.countId, widget.round);
    final f = _search.text.trim().toLowerCase();
    final shown = f.isEmpty
        ? items
        : items.where((t) => '${t['name']}'.toLowerCase().contains(f) || '${t['barcode'] ?? ''}'.toLowerCase().contains(f)).toList();
    final doneN = items.where((t) => t['counted'] == true || q.pendingQty(widget.countId, widget.round, '${t['product_id']}') > 0).length;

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
              SizedBox(
                width: 64,
                child: TextField(
                  controller: _qty,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  textAlign: TextAlign.center,
                  decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), labelText: 'Qty'),
                ),
              ),
            ]),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: _openCamera,
                  icon: const Icon(Icons.photo_camera_outlined),
                  label: const Text('Scan with camera'),
                  style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(onPressed: _submitTyped, style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 18)), child: const Text('Add')),
            ]),
            if (_msg.isNotEmpty)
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
            if (shown.isEmpty)
              const Padding(padding: EdgeInsets.all(30), child: Center(child: Text('No items', style: TextStyle(color: Colors.black54)))),
            for (final t in shown) _itemTile(q, t),
            if (pend.isNotEmpty) ...[
              const Padding(padding: EdgeInsets.fromLTRB(16, 14, 16, 4), child: Text('Waiting to upload', style: TextStyle(fontWeight: FontWeight.w700))),
              for (final s in pend.reversed.take(12))
                ListTile(
                  dense: true,
                  leading: Icon(s.kind == 'carton' ? Icons.inventory_2_outlined : Icons.qr_code_2, size: 20),
                  title: Text(s.label, maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text(s.kind == 'carton' ? s.value : '+${_n(s.qty)}'),
                  trailing: TextButton(onPressed: () => q.undo(s.uuid), child: const Text('Undo')),
                ),
            ],
          ]),
        ),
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
                    : Text(widget.round == 1 ? 'Done counting' : 'Send recount'),
              ),
            ),
          ),
        ),
      ]),
    );
  }

  Widget _itemTile(ScanQueue q, Map<String, dynamic> t) {
    final pid = '${t['product_id']}';
    final waiting = q.pendingQty(widget.countId, widget.round, pid);
    final counted = t['counted'] == true;
    Widget chip;
    if (waiting > 0) {
      chip = _chip('+${_n(waiting)} waiting', const Color(0xFFFEF3C7), const Color(0xFF92400E));
    } else if (counted) {
      chip = _chip('Counted', const Color(0xFFDCFCE7), const Color(0xFF166534));
    } else {
      chip = _chip('Not counted', const Color(0xFFF1F5F9), const Color(0xFF475569));
    }
    return ListTile(
      title: Text('${t['name']}', maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text([if ((t['barcode'] ?? '') != '') '${t['barcode']}', if ((t['zone'] ?? '') != '') 'Zone ${t['zone']}'].join('  ·  ')),
      trailing: chip,
      onTap: () => _countItem(t),
    );
  }

  Widget _chip(String s, Color bg, Color fg) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(999)),
        child: Text(s, style: TextStyle(color: fg, fontSize: 12, fontWeight: FontWeight.w700)),
      );
}
