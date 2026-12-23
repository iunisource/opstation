import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/app_database_provider.dart';
import '../../auth/providers/auth_controller.dart';
import '../services/vehicle_scan_service.dart';
import 'vehicle_scan_page.dart';

/// Opens the camera, reads the vehicle QR and assigns that vehicle to the signed-in driver.
/// Returns the vehicle, or null when the driver went back or the scan was refused (the reason
/// is shown). Used before a delivery job or a free route starts when scan-to-start is on.
Future<Map<String, dynamic>?> scanVehicleForStart(BuildContext context, WidgetRef ref) async {
  final user = ref.read(authControllerProvider).valueOrNull;
  final org = user?.organizationId ?? '';
  final messenger = ScaffoldMessenger.of(context);
  final code = await Navigator.of(context).push<String>(MaterialPageRoute(builder: (_) => const VehicleScanPage()));
  if (code == null || !context.mounted) return null;
  try {
    final v = await VehicleScan.claim(ref.read(appDatabaseProvider), org, code);
    messenger.showSnackBar(SnackBar(content: Text('Vehicle ${v['reg_no'] ?? ''} assigned to you')));
    return v;
  } on StateError catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(e.message)));
    return null;
  } catch (_) {
    messenger.showSnackBar(const SnackBar(content: Text('Could not read the vehicle. Try again.')));
    return null;
  }
}
