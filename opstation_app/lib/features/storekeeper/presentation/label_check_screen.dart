import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../auth/providers/auth_controller.dart';
import '../data/count_api.dart';
import 'scan_camera_page.dart';

final _cartonLabel = RegExp(r'^C-\d{4}-\d{3,}$', caseSensitive: false);

/// Scan a carton label (or an item barcode) and see what it is, without counting anything.
class LabelCheckScreen extends ConsumerStatefulWidget {
  const LabelCheckScreen({super.key});
  @override
  ConsumerState<LabelCheckScreen> createState() => _LabelCheckScreenState();
}

class _Result {
  final String code, title, line;
  final bool ok;
  final String? status;
  _Result(this.code, this.title, this.line, this.ok, {this.status});
}

class _LabelCheckScreenState extends ConsumerState<LabelCheckScreen> {
  final _ctl = TextEditingController();
  final List<_Result> _history = [];
  bool _busy = false;

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  Future<ScanReply> _check(String raw) async {
    final code = raw.trim();
    if (code.isEmpty) return const ScanReply(false, 'Nothing to check');
    final org = ref.read(authControllerProvider).valueOrNull?.organizationId;
    if (org == null) return const ScanReply(false, 'Not signed in');
    _Result res;
    try {
      if (_cartonLabel.hasMatch(code)) {
        final no = code.toUpperCase();
        final rows = await CountApi.cartonLabels(org, [no]).timeout(const Duration(seconds: 12));
        if (rows.isEmpty) {
          res = _Result(no, 'Carton label not known', 'No carton with this number.', false);
        } else {
          final r = rows.first;
          final st = '${r['status']}';
          final pieces = (r['qty'] as num?) ?? 0;
          res = _Result(no, '${r['product']}', 'Carton of ${pieces % 1 == 0 ? pieces.toInt() : pieces} pieces', st == 'in_stock', status: st);
        }
      } else {
        final rows = await CountApi.findProduct(org, code).timeout(const Duration(seconds: 12));
        if (rows.isEmpty) {
          res = _Result(code, 'Not recognised', 'No item with this barcode or name.', false);
        } else {
          final r = rows.first;
          final more = rows.length > 1 ? ' (+${rows.length - 1} more match)' : '';
          res = _Result(code, '${r['name']}', 'Barcode ${r['barcode'] ?? '-'}$more', true, status: 'item');
        }
      }
    } catch (_) {
      return const ScanReply(false, 'Could not check this one. You need a connection.');
    }
    if (mounted) setState(() => _history.insert(0, res));
    return ScanReply(res.ok, '${res.title}: ${res.line}');
  }

  Future<void> _typed() async {
    if (_busy) return;
    setState(() => _busy = true);
    final r = await _check(_ctl.text);
    scanBeep(r.ok);
    if (mounted) {
      setState(() => _busy = false);
      if (r.ok) _ctl.clear();
      if (!r.ok) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(r.message)));
    }
  }

  Future<void> _camera() async {
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ScanCameraPage(title: 'Label check', onCode: (ctx, c) => _check(c)),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Label check', style: TextStyle(fontWeight: FontWeight.w700))),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Column(children: [
            Row(children: [
              Expanded(
                child: TextField(
                  controller: _ctl,
                  textInputAction: TextInputAction.search,
                  decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), labelText: 'Scan or type a carton label or barcode', prefixIcon: Icon(Icons.qr_code_2)),
                  onSubmitted: (_) => _typed(),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(onPressed: _busy ? null : _typed, style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16)), child: const Text('Check')),
            ]),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _camera,
                icon: const Icon(Icons.photo_camera_outlined),
                label: const Text('Scan with camera'),
                style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
              ),
            ),
          ]),
        ),
        Expanded(
          child: _history.isEmpty
              ? const Center(child: Padding(padding: EdgeInsets.all(30), child: Text('Scan a label to see what it is and whether it is still in stock. This does not count anything.', textAlign: TextAlign.center, style: TextStyle(color: Colors.black54))))
              : ListView.builder(
                  itemCount: _history.length,
                  itemBuilder: (_, i) {
                    final r = _history[i];
                    final c = r.ok ? const Color(0xFF166534) : const Color(0xFFB91C1C);
                    return Card(
                      margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                      child: ListTile(
                        leading: Icon(r.ok ? Icons.check_circle : Icons.error, color: c),
                        title: Text(r.title, style: const TextStyle(fontWeight: FontWeight.w700)),
                        subtitle: Text('${r.code}\n${r.line}'),
                        isThreeLine: true,
                        trailing: r.status == null || r.status == 'item' ? null : Text(_statusText(r.status!), style: TextStyle(color: c, fontWeight: FontWeight.w800)),
                      ),
                    );
                  },
                ),
        ),
      ]),
    );
  }

  static String _statusText(String s) {
    switch (s) {
      case 'in_stock': return 'IN STOCK';
      case 'dispatched': return 'SENT OUT';
      case 'opened': return 'OPENED';
      case 'void': return 'CANCELLED';
      default: return s.toUpperCase();
    }
  }
}

/// The entry point for org admins: a button on their home screen that opens the label check.
class LabelCheckFab extends StatelessWidget {
  const LabelCheckFab({super.key});
  @override
  Widget build(BuildContext context) => FloatingActionButton.extended(
        heroTag: 'label_check',
        onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const LabelCheckScreen())),
        icon: const Icon(Icons.qr_code_scanner),
        label: const Text('Label check', style: TextStyle(fontWeight: FontWeight.w700)),
      );
}
