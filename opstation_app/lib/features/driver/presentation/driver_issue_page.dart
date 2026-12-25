import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

import '../../../core/database/app_database_provider.dart';
import '../../../core/services/device_gps_service.dart';
import '../../auth/providers/auth_controller.dart';
import '../services/vehicle_issue_service.dart';
import '../ui/driver_colors.dart';
import '../ui/driver_i18n.dart';
import '../ui/driver_widgets.dart';

/// "Report a vehicle issue": what is wrong, how serious, a photo and a note. The office sees it on
/// the Fleet screen of the web portal, with the vehicle marked red / amber until it is resolved.
class DriverIssuePage extends ConsumerStatefulWidget {
  const DriverIssuePage({super.key});

  @override
  ConsumerState<DriverIssuePage> createState() => _DriverIssuePageState();
}

class _DriverIssuePageState extends ConsumerState<DriverIssuePage> {
  static const _icons = <String, IconData>{
    'brakes': Icons.album_outlined,
    'tyre': Icons.trip_origin,
    'engine': Icons.settings_outlined,
    'fluids': Icons.water_drop_outlined,
    'battery': Icons.battery_alert_outlined,
    'lights': Icons.lightbulb_outline,
    'accident': Icons.car_crash_outlined,
    'body': Icons.ac_unit,
    'other': Icons.more_horiz,
  };

  String? _cat;
  bool _changing = false;
  String? _sev;
  String? _photo;
  final _note = TextEditingController();
  bool _sending = false;
  Map<String, dynamic>? _vehicle;
  List<Map<String, dynamic>> _all = [];

  @override
  void initState() {
    super.initState();
    _loadVehicle();
  }

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  Future<void> _loadVehicle() async {
    final user = ref.read(authControllerProvider).valueOrNull;
    final org = user?.organizationId ?? '';
    if (org.isEmpty) return;
    final db = ref.read(appDatabaseProvider);
    final all = await VehicleIssues.savedVehicles(db, org);
    final mine = await VehicleIssues.myVehicle(db, org, user!.id);
    if (mounted) {
      setState(() {
        _all = all;
        _vehicle = mine;
      });
    }
  }

  Future<void> _pickPhoto() async {
    try {
      final f = await ImagePicker().pickImage(
        source: ImageSource.camera,
        maxWidth: 1600,
        maxHeight: 1600,
        imageQuality: 70,
      );
      if (f != null && mounted) setState(() => _photo = f.path);
    } catch (_) {}
  }

  Future<void> _chooseVehicle() async {
    final v = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      backgroundColor: DC.card,
      builder: (ctx) => DriverScope(
        child: SafeArea(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.all(16),
            children: [
              Bi.w('novehicle', color: DC.ink, urSize: 22, enSize: 12),
              const SizedBox(height: 8),
              for (final v in _all)
                ListTile(
                  title: Text('${v['reg_no'] ?? ''}',
                      style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w800,
                          color: DC.ink)),
                  subtitle: Text(
                      '${v['make'] ?? ''} ${v['model'] ?? ''}'.trim(),
                      style: TextStyle(color: DC.mute)),
                  onTap: () => Navigator.of(ctx).pop(v),
                ),
            ],
          ),
        ),
      ),
    );
    if (v != null && mounted) setState(() => _vehicle = v);
  }

  Future<void> _send() async {
    if (_cat == null || _sev == null || _sending) return;
    setState(() => _sending = true);
    final user = ref.read(authControllerProvider).valueOrNull;
    final db = ref.read(appDatabaseProvider);
    final fix = await ref
        .read(deviceGpsServiceProvider)
        .getQuickFix(maxAge: const Duration(minutes: 10));
    final note = _note.text.trim();
    await VehicleIssues.report(
      db,
      orgId: user?.organizationId ?? '',
      vehicleId: _vehicle?['id'] as String?,
      vehicleReg: _vehicle?['reg_no'] as String?,
      category: _cat!,
      severity: _sev!,
      note: note.isEmpty ? null : note,
      photoPath: _photo,
      lat: fix?.lat,
      lng: fix?.lng,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
          content: Text('${urWord('issuesent')}  /  ${enWord('issuesent')}')),
    );
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    final ready = _cat != null && _sev != null && !_sending;

    Widget tile(String c) {
      final on = _cat == c;
      return InkWell(
        onTap: () => setState(() {
          _cat = c;
          _changing = false;
        }),
        borderRadius: BorderRadius.circular(16),
        child: Container(
          decoration: BoxDecoration(
            color: on ? DC.blue : DC.card,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: on ? DC.blue : DC.line, width: 2),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(_icons[c], size: 28, color: on ? Colors.white : DC.ink),
              const SizedBox(height: 2),
              Bi.w('c_$c',
                  color: on ? Colors.white : DC.ink,
                  urSize: 15,
                  enSize: 10,
                  align: TextAlign.center,
                  shrink: true),
            ],
          ),
        ),
      );
    }

    // "Does it still run?": three trucks (check green, wrench yellow, cross red). The saved
    // severity values are the same as before (can_drive / repair_soon / cannot_drive).
    Widget sev(String s, Color color, Color fg) {
      final on = _sev == s;
      final key = switch (s) {
        'can_drive' => 'runsfine',
        'repair_soon' => 'needsrepair',
        _ => 'wontrun',
      };
      final badge = switch (s) {
        'can_drive' => Icons.check,
        'repair_soon' => Icons.build,
        _ => Icons.close,
      };
      return Expanded(
        child: InkWell(
          onTap: () => setState(() => _sev = s),
          borderRadius: BorderRadius.circular(16),
          child: Container(
            height: 92,
            padding: const EdgeInsets.symmetric(horizontal: 4),
            decoration: BoxDecoration(
              color: on ? color : DC.card,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: color, width: on ? 3 : 2),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                BadgedIcon(
                    icon: Icons.local_shipping,
                    badge: badge,
                    size: 30,
                    color: on ? fg : DC.ink,
                    badgeBg: color == DC.yellow ? DC.dk : color,
                    badgeFg: color == DC.yellow ? DC.yellow : Colors.white),
                const SizedBox(height: 4),
                Bi.w(key,
                    color: on ? fg : DC.ink,
                    urSize: 16,
                    enSize: 10,
                    align: TextAlign.center,
                    shrink: true),
              ],
            ),
          ),
        ),
      );
    }

    return DriverScope(
      child: DriverDir(
        child: Scaffold(
          backgroundColor: DC.bg,
          appBar: AppBar(
            backgroundColor: DC.card,
            foregroundColor: DC.ink,
            surfaceTintColor: DC.card,
            toolbarHeight: 58,
            leading: const BackButton(),
            title: Bi.w('reportissue', color: DC.ink, urSize: 22, enSize: 12),
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            children: [
              InkWell(
                onTap: _all.isEmpty ? null : _chooseVehicle,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  decoration: BoxDecoration(
                      color: DC.card, borderRadius: BorderRadius.circular(14)),
                  child: Row(
                    children: [
                      TruckIcon(size: 24, color: DC.ink),
                      const SizedBox(width: 10),
                      Expanded(
                        child: _vehicle == null
                            ? Bi.w('novehicle',
                                color: DC.mute, urSize: 17, enSize: 11)
                            : LtrText('${_vehicle!['reg_no'] ?? ''}',
                                style: TextStyle(
                                    fontSize: 22,
                                    fontWeight: FontWeight.w900,
                                    color: DC.ink)),
                      ),
                      if (_all.length > 1)
                        Icon(Icons.expand_more, color: DC.mute),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),
              // One question at a time. 1: what is wrong (nine pictures). After a tap the chosen one
              // stays on top and can be changed (tap it).
              if (_cat == null || _changing) ...[
                Bi.w('whatwrong', color: DC.ink, urSize: 20, enSize: 12),
                const SizedBox(height: 8),
                GridView.count(
                  crossAxisCount: 3,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                  childAspectRatio: 1.15,
                  children: [for (final c in VehicleIssues.categories) tile(c)],
                ),
              ] else ...[
                InkWell(
                  onTap: () => setState(() => _changing = true),
                  borderRadius: BorderRadius.circular(16),
                  child: Container(
                    height: 64,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(
                      color: DC.blue,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Row(children: [
                      Icon(_icons[_cat!], size: 30, color: Colors.white),
                      const SizedBox(width: 12),
                      Expanded(
                          child: Bi.w('c_$_cat',
                              color: Colors.white, urSize: 20, enSize: 12)),
                      const Icon(Icons.edit, size: 22, color: Colors.white70),
                    ]),
                  ),
                ),
                const SizedBox(height: 16),
                Bi.w('stillruns', color: DC.ink, urSize: 20, enSize: 12),
                const SizedBox(height: 8),
                Row(
                  children: [
                    sev('can_drive', DC.green, Colors.white),
                    const SizedBox(width: 8),
                    sev('repair_soon', DC.yellow, DC.dk),
                    const SizedBox(width: 8),
                    sev('cannot_drive', DC.red, Colors.white),
                  ],
                ),
                if (_sev != null) ...[
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      InkWell(
                        onTap: _pickPhoto,
                        borderRadius: BorderRadius.circular(14),
                        child: Container(
                          width: 96,
                          height: 96,
                          decoration: BoxDecoration(
                            color: DC.card,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: DC.line, width: 2),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: _photo != null
                              ? Image.file(File(_photo!), fit: BoxFit.cover)
                              : Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Icon(Icons.photo_camera_outlined,
                                        size: 30, color: DC.ink),
                                    Bi.w('photo',
                                        color: DC.ink,
                                        urSize: 14,
                                        enSize: 10,
                                        align: TextAlign.center),
                                  ],
                                ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          controller: _note,
                          minLines: 3,
                          maxLines: 3,
                          style: TextStyle(color: DC.ink, fontSize: 16),
                          decoration: InputDecoration(
                            hintText: '${urWord('note')} / ${enWord('note')}',
                            filled: true,
                            fillColor: DC.card,
                            border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(14),
                                borderSide: BorderSide.none),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 20),
                  SizedBox(
                    height: 56,
                    child: ElevatedButton(
                      onPressed: ready ? _send : null,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: DC.blue,
                        foregroundColor: Colors.white,
                        disabledBackgroundColor: DC.grey,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(18)),
                      ),
                      child: _sending
                          ? const SizedBox(
                              width: 26,
                              height: 26,
                              child: CircularProgressIndicator(
                                  strokeWidth: 3, color: Colors.white))
                          : Bi.w('sendoffice',
                              color: Colors.white,
                              urSize: 24,
                              enSize: 14,
                              align: TextAlign.center),
                    ),
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }
}
