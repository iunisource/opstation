import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../core/theme/app_theme.dart';
import 'fleet_common.dart';

/// Vehicle QR codes and the "drivers scan to start" switch (SQL 546).

/// The company setting (app_config): drivers must scan the vehicle's QR to start a route.
const kFleetScanKey = 'org.fleet_scan_start';

/// What the printed QR holds. The driver app only accepts codes that start with OPSVEH:.
String? vehicleQrData(Map v) {
  final t = '${v['qr_token'] ?? ''}'.trim();
  return t.isEmpty ? null : 'OPSVEH:$t';
}

Future<String?> _qrPngDataUrl(String data) async {
  final painter = QrPainter(data: data, version: QrVersions.auto, errorCorrectionLevel: QrErrorCorrectLevel.M, gapless: true);
  final bd = await painter.toImageData(640, format: ui.ImageByteFormat.png);
  if (bd == null) return null;
  return 'data:image/png;base64,${base64Encode(bd.buffer.asUint8List())}';
}

/// One printable page of labels (print / save as PDF): QR, registration number, make and model.
Future<void> printVehicleQrLabels(BuildContext context, List<Map<String, dynamic>> vehicles) async {
  final b = StringBuffer()
    ..write('<style>.lbl{width:9.2cm;border:1px dashed #94a3b8;border-radius:10px;display:inline-block;text-align:center;'
        'margin:6px;padding:12px 10px;page-break-inside:avoid;vertical-align:top}'
        '.lbl img{width:7.4cm;height:7.4cm}.reg{font-size:26px;font-weight:bold;letter-spacing:1px;margin-top:4px}'
        '.sub{font-size:13px;color:#475569;margin-top:2px}.hint{font-size:11px;color:#64748b;margin-top:8px}</style>')
    ..write('<h1>Vehicle QR labels</h1><div class="meta">${vehicles.length} vehicle${vehicles.length == 1 ? '' : 's'}'
        ' · cut along the dashed line and paste on the vehicle</div>');
  var made = 0;
  for (final v in vehicles) {
    final data = vehicleQrData(v);
    if (data == null) continue;
    final png = await _qrPngDataUrl(data);
    if (png == null) continue;
    made++;
    b.write('<div class="lbl"><img src="$png" alt="QR">'
        '<div class="reg">${esc(v['reg_no'])}</div>'
        '<div class="sub">${esc(vehicleTitle(v))}</div>'
        '<div class="hint">Scan with the Opstation driver app to start your route</div></div>');
  }
  if (made == 0) {
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('No QR codes yet. Run SQL 546 first.')));
    }
    return;
  }
  openPrint('Vehicle QR labels', b.toString());
}

/// Shows one vehicle's QR with Print label.
Future<void> showVehicleQr(BuildContext context, Map<String, dynamic> v) {
  final data = vehicleQrData(v);
  return showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('QR for ${v['reg_no']}'),
      content: SizedBox(
        width: 300,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (data == null)
            const Text('This vehicle has no QR yet. Run SQL 546, then reopen this page.',
                style: TextStyle(color: AppTheme.textSecondary))
          else ...[
            Container(
              color: Colors.white,
              padding: const EdgeInsets.all(8),
              child: QrImageView(data: data, version: QrVersions.auto, size: 240, gapless: true),
            ),
            const SizedBox(height: 8),
            Text('${v['reg_no']}', style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 18)),
            Text(vehicleTitle(v), style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
          ],
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
        if (data != null)
          ElevatedButton.icon(
            onPressed: () => printVehicleQrLabels(ctx, [v]),
            icon: const Icon(Icons.print_outlined, size: 16),
            label: const Text('Print label'),
          ),
      ],
    ),
  );
}

/// Fleet settings: the "drivers must scan the vehicle QR to start a route" switch. Same
/// company setting as in Admin Settings.
Future<void> showFleetScanSettings(BuildContext context, String orgId) async {
  var on = false;
  try {
    final r = await fleetDb.from('app_config').select('value').eq('org_id', orgId).eq('key', kFleetScanKey).limit(1);
    on = (r as List).isNotEmpty && '${r.first['value']}' == 'true';
  } catch (_) {}
  if (!context.mounted) return;
  String? err;
  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(builder: (ctx, setD) {
      return AlertDialog(
        title: const Text('Fleet settings'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: on,
              title: const Text('Drivers scan the vehicle QR to start a route'),
              subtitle: const Text(
                  'On: the driver app has no "Slide to start". Scanning the QR on the vehicle starts the route and '
                  'assigns that vehicle to the driver. Off: works as before. Assigning drivers by hand here works either way.',
                  style: TextStyle(fontSize: 12)),
              onChanged: (v) async {
                setD(() { on = v; err = null; });
                try {
                  await fleetDb.from('app_config').upsert({
                    'key': kFleetScanKey,
                    'value': v ? 'true' : 'false',
                    'org_id': orgId,
                  }, onConflict: 'key,org_id,branch_id');
                } catch (e) {
                  setD(() { on = !v; err = 'Could not save. Try again.'; });
                }
              },
            ),
            if (err != null) Text(err!, style: const TextStyle(color: AppTheme.danger, fontSize: 12.5)),
          ]),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
      );
    }),
  );
}
