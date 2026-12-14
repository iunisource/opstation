import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

/// What the screen that owns the scan says about a code that was just read.
class ScanReply {
  final bool ok;
  final String message;
  const ScanReply(this.ok, this.message);
}

void scanBeep(bool ok) {
  if (ok) {
    SystemSound.play(SystemSoundType.click);
    HapticFeedback.lightImpact();
  } else {
    HapticFeedback.heavyImpact();
  }
}

/// Full-screen camera that keeps reading until the person taps Done. Each code goes to [onCode]
/// (with the pieces per scan shown at the bottom when [showQty] is on) and its answer is shown on screen.
class ScanCameraPage extends StatefulWidget {
  final String title;
  final Future<ScanReply> Function(String code, int qty) onCode;
  final bool showQty;
  final bool closeOnFirst;
  const ScanCameraPage({super.key, required this.title, required this.onCode, this.showQty = true, this.closeOnFirst = false});

  @override
  State<ScanCameraPage> createState() => _ScanCameraPageState();
}

class _ScanCameraPageState extends State<ScanCameraPage> {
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
  ScanReply? _reply;
  bool _busy = false;
  int _qty = 1;
  int _count = 0;
  Timer? _clear;

  @override
  void dispose() {
    _clear?.cancel();
    _ctl.dispose();
    super.dispose();
  }

  Future<void> _onDetect(BarcodeCapture cap) async {
    if (_busy) return;
    final code = cap.barcodes.map((b) => b.rawValue).firstWhere((v) => v != null && v.trim().isNotEmpty, orElse: () => null);
    if (code == null) return;
    final now = DateTime.now();
    // The same label held in front of the camera must not count again for a moment.
    if (code == _last && now.difference(_lastAt) < const Duration(milliseconds: 2500)) return;
    _busy = true;
    _last = code;
    _lastAt = now;
    ScanReply r;
    try {
      r = await widget.onCode(code.trim(), _qty);
    } catch (e) {
      r = const ScanReply(false, 'Could not read that one. Try again.');
    }
    scanBeep(r.ok);
    if (!mounted) return;
    setState(() {
      _reply = r;
      if (r.ok) _count++;
    });
    _clear?.cancel();
    _clear = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _reply = null);
    });
    _busy = false;
    if (r.ok && widget.closeOnFirst && mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final r = _reply;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(widget.title),
        actions: [
          IconButton(icon: const Icon(Icons.flashlight_on_outlined), tooltip: 'Torch', onPressed: () => _ctl.toggleTorch()),
          IconButton(icon: const Icon(Icons.cameraswitch_outlined), tooltip: 'Switch camera', onPressed: () => _ctl.switchCamera()),
        ],
      ),
      body: Stack(children: [
        MobileScanner(controller: _ctl, onDetect: _onDetect),
        Center(
          child: IgnorePointer(
            child: Container(
              width: MediaQuery.of(context).size.width * 0.8,
              height: MediaQuery.of(context).size.width * 0.45,
              decoration: BoxDecoration(border: Border.all(color: Colors.white70, width: 2), borderRadius: BorderRadius.circular(14)),
            ),
          ),
        ),
        if (r != null)
          Positioned(
            left: 12, right: 12, top: 12,
            child: Material(
              color: r.ok ? const Color(0xFF15803D) : const Color(0xFFB91C1C),
              borderRadius: BorderRadius.circular(12),
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Row(children: [
                  Icon(r.ok ? Icons.check_circle : Icons.error, color: Colors.white),
                  const SizedBox(width: 10),
                  Expanded(child: Text(r.message, style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600))),
                ]),
              ),
            ),
          ),
        Positioned(
          left: 0, right: 0, bottom: 0,
          child: SafeArea(
            top: false,
            child: Container(
              color: Colors.black87,
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
              child: Row(children: [
                if (widget.showQty) ...[
                  IconButton(
                    onPressed: _qty > 1 ? () => setState(() => _qty--) : null,
                    icon: const Icon(Icons.remove_circle_outline, color: Colors.white), iconSize: 34),
                  Text('$_qty', style: const TextStyle(color: Colors.white, fontSize: 28, fontWeight: FontWeight.w800)),
                  IconButton(
                    onPressed: () => setState(() => _qty++),
                    icon: const Icon(Icons.add_circle_outline, color: Colors.white), iconSize: 34),
                  const SizedBox(width: 6),
                  const Expanded(child: Text('per scan', style: TextStyle(color: Colors.white70))),
                ] else
                  Expanded(child: Text('$_count read', style: const TextStyle(color: Colors.white70))),
                FilledButton(onPressed: () => Navigator.of(context).pop(), child: Text('Done${_count > 0 ? ' ($_count)' : ''}')),
              ]),
            ),
          ),
        ),
      ]),
    );
  }
}
