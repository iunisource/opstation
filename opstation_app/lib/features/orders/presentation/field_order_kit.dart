import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../../core/database/app_database.dart';
import '../../../core/theme/app_colors.dart';

// Small pieces of the salesperson order screen: number helpers, pack text,
// stock labels, the quantity keypad, the free-piece picker and the scanner.

final _rs = NumberFormat('#,##,##0.##', 'en_US');

/// 1,23,450 or 12.5 (rupees, no trailing zeros).
String fmtRs(num v) => _rs.format(v);

String fmtQty(num v) {
  final d = v.toDouble();
  return d % 1 == 0 ? d.toStringAsFixed(0) : d.toStringAsFixed(2);
}

/// Pieces in one pack of [p], or 0 when the product has no pack.
int packOf(CatalogProductRow p) {
  final u = p.unitsPerCarton ?? 0;
  return u > 1 ? u : 0;
}

String packNameOf(CatalogProductRow p) {
  final n = p.packName?.trim() ?? '';
  return n.isEmpty ? 'Pack' : n;
}

/// "3 Ctn + 4", "2 Ctn" or "15 pcs". Packs only when [packs] is on and the
/// product has a pack.
String qtyText(double pcs, CatalogProductRow p, {required bool packs}) {
  final pack = packs ? packOf(p) : 0;
  if (pack == 0 || pcs % 1 != 0) return '${fmtQty(pcs)} pcs';
  final n = pcs.toInt();
  final b = n ~/ pack, r = n % pack;
  final name = packNameOf(p);
  if (b > 0 && r > 0) return '$b $name + $r';
  if (b > 0) return '$b $name';
  return '$r pcs';
}

enum StockTone { unknown, ok, low, out }

class StockInfo {
  final StockTone tone;
  final double? qty;
  const StockInfo(this.tone, this.qty);
  static const unknown = StockInfo(StockTone.unknown, null);
}

/// Stock of a product from the phone's copy. [all] empty = never fetched.
StockInfo stockOf(CatalogProductRow p, Map<String, double> all) {
  if (all.isEmpty) return StockInfo.unknown;
  final q = all[p.id] ?? 0;
  if (q <= 0) return StockInfo(StockTone.out, q);
  final few = packOf(p) > 0 ? packOf(p) : 12;
  if (q <= few) return StockInfo(StockTone.low, q);
  return StockInfo(StockTone.ok, q);
}

Color stockColor(StockTone t) {
  switch (t) {
    case StockTone.out:
      return AppColors.dangerDark;
    case StockTone.low:
      return AppColors.warningDark;
    case StockTone.ok:
      return const Color(0xFF047857);
    case StockTone.unknown:
      return AppColors.textSecondaryLight;
  }
}

/// "In stock" / "Few left" / "Out of stock" or the exact count.
String stockLabel(StockInfo s, {required String style, required bool canOrderOut}) {
  if (s.tone == StockTone.unknown) return '';
  if (s.tone == StockTone.out) {
    return canOrderOut ? 'Out of stock, can still order' : 'Out of stock';
  }
  if (style == 'qty') return '${fmtQty(s.qty ?? 0)} in stock';
  return s.tone == StockTone.low ? 'Few left' : 'In stock';
}

// ---------------------------------------------------------------------------
// Quantity keypad
// ---------------------------------------------------------------------------

/// Bottom sheet with big keys to enter how many. Returns the new quantity in
/// pieces (0 = remove), or null when closed without saving.
Future<double?> showQtyKeypad(
  BuildContext context, {
  required CatalogProductRow product,
  required double current,
  required bool packs,
  double? lastQty,
  String stockText = '',
  Color stockFg = AppColors.textSecondaryLight,
}) {
  return showModalBottomSheet<double>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.white,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
    builder: (_) => _QtyKeypad(
      product: product,
      current: current,
      packs: packs,
      lastQty: lastQty,
      stockText: stockText,
      stockFg: stockFg,
    ),
  );
}

class _QtyKeypad extends StatefulWidget {
  final CatalogProductRow product;
  final double current;
  final bool packs;
  final double? lastQty;
  final String stockText;
  final Color stockFg;
  const _QtyKeypad({
    required this.product,
    required this.current,
    required this.packs,
    required this.lastQty,
    required this.stockText,
    required this.stockFg,
  });
  @override
  State<_QtyKeypad> createState() => _QtyKeypadState();
}

class _QtyKeypadState extends State<_QtyKeypad> {
  late int _pack; // pieces per pack, 0 = no pack choice
  late bool _inPacks;
  String _entry = '';

  @override
  void initState() {
    super.initState();
    _pack = widget.packs ? packOf(widget.product) : 0;
    final n = widget.current;
    if (n > 0) {
      if (_pack > 0 && n % _pack == 0) {
        _inPacks = true;
        _entry = (n ~/ _pack).toString();
      } else {
        _inPacks = false;
        _entry = fmtQty(n);
      }
    } else {
      _inPacks = _pack > 0;
    }
  }

  double get _pcs {
    final e = double.tryParse(_entry) ?? 0;
    return _inPacks ? e * _pack : e;
  }

  void _key(String k) {
    setState(() {
      if (k == 'C') {
        _entry = '';
      } else if (k == '⌫') {
        if (_entry.isNotEmpty) _entry = _entry.substring(0, _entry.length - 1);
      } else if (_entry.replaceAll('.', '').length < 5) {
        _entry = (_entry == '0' ? '' : _entry) + k;
      }
    });
    HapticFeedback.selectionClick();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.product;
    final name = packNameOf(p);
    final inCart = widget.current > 0;
    final pcs = _pcs;
    final last = widget.lastQty;
    final chips = <(String, VoidCallback)>[
      if (last != null && last > 0)
        ('Same as last: ${fmtQty(last)} pcs', () => setState(() { _inPacks = false; _entry = fmtQty(last); })),
      if (_pack > 0)
        for (final b in const [1, 2, 5, 10]) ('$b $name', () => setState(() { _inPacks = true; _entry = '$b'; }))
      else
        for (final b in const [1, 6, 12, 24]) ('$b pcs', () => setState(() { _inPacks = false; _entry = '$b'; })),
    ];
    final meta = 'Rs ${fmtRs(p.sellingPrice)} a piece${_pack > 0 ? ' · $name of $_pack' : ''}';
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(p.name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800, height: 1.3)),
          const SizedBox(height: 3),
          Text.rich(TextSpan(
            style: const TextStyle(fontSize: 12.5, color: AppColors.textSecondaryLight),
            children: [
              TextSpan(text: meta),
              if (widget.stockText.isNotEmpty)
                TextSpan(text: ' · ${widget.stockText}', style: TextStyle(color: widget.stockFg, fontWeight: FontWeight.w600)),
            ],
          )),
          const SizedBox(height: 10),
          if (_pack > 0) ...[
            Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(color: const Color(0xFFF1F5F9), borderRadius: BorderRadius.circular(12)),
              child: Row(children: [
                for (final u in [true, false])
                  Expanded(
                    child: GestureDetector(
                      onTap: () => setState(() => _inPacks = u),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 120),
                        height: 40,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: _inPacks == u ? Colors.white : Colors.transparent,
                          borderRadius: BorderRadius.circular(9),
                          boxShadow: _inPacks == u
                              ? const [BoxShadow(color: Color(0x26000000), blurRadius: 3, offset: Offset(0, 1))]
                              : null,
                        ),
                        child: Text(u ? '$name ($_pack pcs)' : 'Pieces',
                            style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                                color: _inPacks == u ? AppColors.textPrimaryLight : AppColors.textSecondaryLight)),
                      ),
                    ),
                  ),
              ]),
            ),
            const SizedBox(height: 10),
          ],
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              border: Border.all(color: AppColors.primary, width: 2),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
              Expanded(
                child: Text('${_entry.isEmpty ? '0' : _entry} ${_inPacks ? name : 'pcs'}',
                    style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w800)),
              ),
              Text('${fmtQty(pcs)} pcs\nRs ${fmtRs(pcs * p.sellingPrice)}',
                  textAlign: TextAlign.right,
                  style: const TextStyle(fontSize: 13, color: Color(0xFF334155), height: 1.35)),
            ]),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 38,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: chips.length,
              separatorBuilder: (_, __) => const SizedBox(width: 6),
              itemBuilder: (_, i) => OutlinedButton(
                onPressed: chips[i].$2,
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.textPrimaryLight,
                  side: const BorderSide(color: Color(0xFFCBD5E1)),
                  shape: const StadiumBorder(),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                child: Text(chips[i].$1, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
              ),
            ),
          ),
          const SizedBox(height: 10),
          GridView.count(
            crossAxisCount: 3,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 6,
            crossAxisSpacing: 6,
            childAspectRatio: 2.4,
            children: [
              for (final k in const ['1', '2', '3', '4', '5', '6', '7', '8', '9', 'C', '0', '⌫'])
                Material(
                  color: const Color(0xFFF1F5F9),
                  borderRadius: BorderRadius.circular(12),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () => _key(k),
                    child: Center(
                      child: k == '⌫'
                          ? const Icon(Icons.backspace_outlined, semanticLabel: 'Delete one digit')
                          : Text(k,
                              semanticsLabel: k == 'C' ? 'Clear' : k,
                              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Row(children: [
            if (inCart) ...[
              Expanded(
                child: SizedBox(
                  height: 54,
                  child: OutlinedButton(
                    onPressed: () => Navigator.pop(context, 0.0),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.dangerDark,
                      side: const BorderSide(color: Color(0xFFFECACA)),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                    ),
                    child: const Text('Remove', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
                  ),
                ),
              ),
              const SizedBox(width: 8),
            ],
            Expanded(
              flex: 2,
              child: SizedBox(
                height: 54,
                child: FilledButton(
                  onPressed: () => Navigator.pop(context, pcs),
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  ),
                  child: Text(inCart ? 'Update order' : 'Add to order',
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                ),
              ),
            ),
          ]),
        ]),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Free-piece picker
// ---------------------------------------------------------------------------

class FreePickRow {
  final CatalogProductRow product;
  final String label;
  final double ordered;
  const FreePickRow(this.product, this.label, this.ordered);
}

/// The shop picks which products make up the free pieces (same grid row).
/// Returns product id -> pieces, adding up to exactly [freeCount].
Future<Map<String, int>?> showFreePicker(
  BuildContext context, {
  required String offerText,
  required int freeCount,
  required List<FreePickRow> rows,
  required Map<String, int> initial,
}) {
  return showModalBottomSheet<Map<String, int>>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.white,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
    builder: (_) => _FreePicker(offerText: offerText, freeCount: freeCount, rows: rows, initial: initial),
  );
}

class _FreePicker extends StatefulWidget {
  final String offerText;
  final int freeCount;
  final List<FreePickRow> rows;
  final Map<String, int> initial;
  const _FreePicker({required this.offerText, required this.freeCount, required this.rows, required this.initial});
  @override
  State<_FreePicker> createState() => _FreePickerState();
}

class _FreePickerState extends State<_FreePicker> {
  late final Map<String, int> _n = {...widget.initial};
  final Map<String, TextEditingController> _ctl = {};

  TextEditingController _box(String id) =>
      _ctl.putIfAbsent(id, () => TextEditingController(text: (_n[id] ?? 0) > 0 ? '${_n[id]}' : ''));

  @override
  void dispose() {
    for (final c in _ctl.values) {
      c.dispose();
    }
    super.dispose();
  }

  int get _sum => _n.values.fold<int>(0, (a, b) => a + b);

  /// Sets one product's pieces, never letting the total pass the free count.
  void _set(String id, int want) {
    final others = _sum - (_n[id] ?? 0);
    final v = want.clamp(0, (widget.freeCount - others).clamp(0, widget.freeCount));
    setState(() => _n[id] = v);
    final c = _box(id);
    final t = v == 0 && want == 0 ? '' : '$v';
    if (c.text != t && !(v == 0 && c.text.isEmpty)) {
      c.value = TextEditingValue(text: t, selection: TextSelection.collapsed(offset: t.length));
    }
  }

  @override
  Widget build(BuildContext context) {
    final f = widget.freeCount;
    final sum = _sum;
    final ready = sum == f;
    final left = sum == f
        ? 'All $f chosen'
        : sum < f
            ? '${f - sum} left to choose'
            : '${sum - f} too many';
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.85),
        child: Padding(
          padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + MediaQuery.of(context).viewInsets.bottom),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text('Choose $f free piece${f == 1 ? '' : 's'}',
                style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
            const SizedBox(height: 4),
            Text(widget.offerText, style: const TextStyle(fontSize: 13, color: Color(0xFF334155), height: 1.4)),
            const SizedBox(height: 10),
            Flexible(
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: widget.rows.length,
                separatorBuilder: (_, __) => const SizedBox(height: 8),
                itemBuilder: (_, i) {
                  final r = widget.rows[i];
                  final v = _n[r.product.id] ?? 0;
                  return Container(
                    padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
                    decoration: BoxDecoration(
                      border: Border.all(color: AppColors.borderLight),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Row(children: [
                      Expanded(
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(r.label, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
                          Text('${fmtQty(r.ordered)} pcs ordered',
                              style: const TextStyle(fontSize: 12, color: AppColors.textSecondaryLight)),
                        ]),
                      ),
                      _RoundBtn(
                        icon: Icons.remove,
                        filled: false,
                        label: 'One less',
                        onTap: v <= 0 ? null : () => _set(r.product.id, v - 1),
                      ),
                      SizedBox(
                        width: 64,
                        child: TextField(
                          controller: _box(r.product.id),
                          keyboardType: TextInputType.number,
                          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
                          decoration: const InputDecoration(
                            isDense: true,
                            hintText: '0',
                            border: InputBorder.none,
                            contentPadding: EdgeInsets.symmetric(vertical: 8),
                          ),
                          onChanged: (t) => _set(r.product.id, int.tryParse(t) ?? 0),
                        ),
                      ),
                      _RoundBtn(
                        icon: Icons.add,
                        filled: true,
                        label: 'One more',
                        onTap: sum >= f ? null : () => _set(r.product.id, v + 1),
                      ),
                    ]),
                  );
                },
              ),
            ),
            const SizedBox(height: 10),
            Text(left,
                style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: ready ? const Color(0xFF047857) : AppColors.warningDark)),
            const SizedBox(height: 10),
            SizedBox(
              height: 54,
              child: FilledButton(
                onPressed: ready
                    ? () => Navigator.pop(context, {
                          for (final e in _n.entries)
                            if (e.value > 0) e.key: e.value,
                        })
                    : null,
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.primary,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
                child: const Text('Save free pieces', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

class _RoundBtn extends StatelessWidget {
  final IconData icon;
  final bool filled;
  final String label;
  final VoidCallback? onTap;
  const _RoundBtn({required this.icon, required this.filled, required this.label, this.onTap});
  @override
  Widget build(BuildContext context) {
    final on = onTap != null;
    return Semantics(
      button: true,
      label: label,
      child: Material(
        color: filled ? (on ? AppColors.primary : const Color(0xFF94A3B8)) : Colors.white,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: filled ? BorderSide.none : const BorderSide(color: Color(0xFFCBD5E1)),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: SizedBox(
            width: 44,
            height: 44,
            child: Icon(icon, color: filled ? Colors.white : (on ? AppColors.textPrimaryLight : AppColors.textTertiaryLight)),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Scanner
// ---------------------------------------------------------------------------

/// What the order screen did with a scanned code.
class FieldScanResult {
  final bool ok;
  final String title;
  final String detail;
  /// Takes the scan back out of the order. Null for unknown codes.
  final VoidCallback? undo;
  const FieldScanResult({required this.ok, required this.title, this.detail = '', this.undo});
}

/// Full-screen camera that keeps reading until Done. Each code goes to
/// [onCode]; the last few scans are listed with Undo on the newest.
class FieldScanPage extends StatefulWidget {
  final FieldScanResult Function(String code) onCode;
  final String Function() summary;
  const FieldScanPage({super.key, required this.onCode, required this.summary});

  @override
  State<FieldScanPage> createState() => _FieldScanPageState();
}

class _FieldScanPageState extends State<FieldScanPage> {
  final _ctl = MobileScannerController(
    detectionSpeed: DetectionSpeed.noDuplicates,
    facing: CameraFacing.back,
    formats: const [
      BarcodeFormat.ean13, BarcodeFormat.ean8, BarcodeFormat.upcA, BarcodeFormat.upcE,
      BarcodeFormat.code128, BarcodeFormat.code39, BarcodeFormat.code93, BarcodeFormat.itf,
      BarcodeFormat.codabar, BarcodeFormat.qrCode,
    ],
  );
  String _last = '';
  DateTime _lastAt = DateTime.fromMillisecondsSinceEpoch(0);
  final List<FieldScanResult> _done = [];
  FieldScanResult? _miss;
  Timer? _clear;

  @override
  void dispose() {
    _clear?.cancel();
    _ctl.dispose();
    super.dispose();
  }

  void _onDetect(BarcodeCapture cap) {
    final code = cap.barcodes
        .map((b) => b.rawValue)
        .firstWhere((v) => v != null && v.trim().isNotEmpty, orElse: () => null);
    if (code == null) return;
    final now = DateTime.now();
    // The same label held in front of the camera must not count again at once.
    if (code == _last && now.difference(_lastAt) < const Duration(milliseconds: 2500)) return;
    _last = code;
    _lastAt = now;
    final r = widget.onCode(code.trim());
    if (r.ok) {
      SystemSound.play(SystemSoundType.click);
      HapticFeedback.lightImpact();
    } else {
      HapticFeedback.heavyImpact();
    }
    if (!mounted) return;
    setState(() {
      if (r.ok) {
        _done.insert(0, r);
        if (_done.length > 6) _done.removeLast();
        _miss = null;
      } else {
        _miss = r;
      }
    });
    _clear?.cancel();
    if (!r.ok) {
      _clear = Timer(const Duration(seconds: 4), () {
        if (mounted) setState(() => _miss = null);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final miss = _miss;
    return Scaffold(
      backgroundColor: const Color(0xFF0B1120),
      appBar: AppBar(
        backgroundColor: const Color(0xFF0B1120),
        foregroundColor: Colors.white,
        title: const Text('Scan to add'),
        actions: [
          IconButton(icon: const Icon(Icons.flashlight_on_outlined), tooltip: 'Torch', onPressed: () => _ctl.toggleTorch()),
          IconButton(icon: const Icon(Icons.cameraswitch_outlined), tooltip: 'Switch camera', onPressed: () => _ctl.switchCamera()),
        ],
      ),
      body: Column(children: [
        Container(
          height: 300,
          margin: const EdgeInsets.fromLTRB(16, 6, 16, 0),
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(borderRadius: BorderRadius.circular(18), color: const Color(0xFF1E293B)),
          child: Stack(fit: StackFit.expand, children: [
            MobileScanner(controller: _ctl, onDetect: _onDetect),
            Center(
              child: IgnorePointer(
                child: Container(
                  width: 260,
                  height: 140,
                  decoration: BoxDecoration(
                    border: Border.all(color: Colors.white70, width: 2),
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
              ),
            ),
            if (miss != null)
              Positioned(
                left: 10,
                right: 10,
                top: 10,
                child: Material(
                  color: AppColors.dangerDark,
                  borderRadius: BorderRadius.circular(12),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Row(children: [
                      const Icon(Icons.error_outline, color: Colors.white),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(miss.detail.isEmpty ? miss.title : '${miss.title}\n${miss.detail}',
                            style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600)),
                      ),
                    ]),
                  ),
                ),
              ),
          ]),
        ),
        const SizedBox(height: 12),
        const Text('Point at the barcode on the pack or the piece',
            style: TextStyle(color: Color(0xFFE2E8F0), fontSize: 14)),
        const SizedBox(height: 12),
        Expanded(
          child: ListView.separated(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: _done.length,
            separatorBuilder: (_, __) => const SizedBox(height: 8),
            itemBuilder: (_, i) {
              final r = _done[i];
              return Container(
                padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
                decoration: BoxDecoration(
                  color: const Color(0xFF111827),
                  border: Border.all(color: const Color(0xFF334155)),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(children: [
                  const Icon(Icons.check, color: Color(0xFF34D399), size: 20),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(r.title, style: const TextStyle(color: Colors.white, fontSize: 13.5, fontWeight: FontWeight.w600)),
                      if (r.detail.isNotEmpty)
                        Text(r.detail, style: const TextStyle(color: Color(0xFFCBD5E1), fontSize: 12)),
                    ]),
                  ),
                  if (i == 0 && r.undo != null)
                    OutlinedButton(
                      onPressed: () {
                        r.undo!();
                        setState(() => _done.removeAt(0));
                      },
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        side: const BorderSide(color: Color(0xFF475569)),
                        minimumSize: const Size(64, 36),
                      ),
                      child: const Text('Undo', style: TextStyle(fontWeight: FontWeight.w700)),
                    ),
                ]),
              );
            },
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
            child: Row(children: [
              Expanded(
                child: Text(widget.summary(),
                    style: const TextStyle(color: Color(0xFFCBD5E1), fontSize: 13)),
              ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(),
                style: FilledButton.styleFrom(minimumSize: const Size(120, 48)),
                child: const Text('Done scanning', style: TextStyle(fontWeight: FontWeight.w700)),
              ),
            ]),
          ),
        ),
      ]),
    );
  }
}
