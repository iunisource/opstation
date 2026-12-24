import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../features/auth/auth_controller.dart';
import '../../features/fleet/fleet_common.dart';
import 'alert_chime.dart';

/// A driver's SOS (SQL 548), shown on every screen of the web portal: a red bar at the top with a
/// chime until someone presses "Open" (goes to Fleet, where it can be acknowledged) or closes it. Reads every 20 seconds.
/// A closed bar stays closed for this browser session; the Fleet menu counter stays until the alert is acknowledged.
class GlobalSosAlert extends ConsumerStatefulWidget {
  const GlobalSosAlert({super.key});

  @override
  ConsumerState<GlobalSosAlert> createState() => _GlobalSosAlertState();
}

class _GlobalSosAlertState extends ConsumerState<GlobalSosAlert> {
  Timer? _timer;
  List<Map<String, dynamic>> _rows = [];
  final Set<String> _chimed = {};
  final Set<String> _hidden = {};
  OverlayEntry? _entry;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _poll());
    _timer = Timer.periodic(const Duration(seconds: 20), (_) => _poll());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _entry?.remove();
    _entry = null;
    super.dispose();
  }

  List<Map<String, dynamic>> get _visible => [
        for (final r in _rows)
          if (!_hidden.contains('${r['id']}')) r
      ];

  Future<void> _poll() async {
    final org = ref.read(currentUserProvider)?.orgId;
    if (org == null || !mounted) return;
    try {
      final r = await fleetDb
          .from('sos_alerts')
          .select('id, user_name, vehicle_reg')
          .eq('org_id', org)
          .eq('is_test', false)
          .eq('status', 'open')
          .gte(
              'created_at',
              DateTime.now()
                  .toUtc()
                  .subtract(const Duration(hours: 48))
                  .toIso8601String())
          .order('created_at', ascending: false);
      if (!mounted) return;
      _rows = List<Map<String, dynamic>>.from(r as List);
      final fresh =
          _visible.where((a) => !_chimed.contains('${a['id']}')).toList();
      if (fresh.isNotEmpty) {
        for (final a in fresh) {
          _chimed.add('${a['id']}');
        }
        AlertChime.play(volume: 0.3);
      }
      _sync();
    } catch (_) {/* before SQL 548 */}
  }

  void _sync() {
    if (_visible.isEmpty) {
      _entry?.remove();
      _entry = null;
      return;
    }
    if (_entry != null) {
      _entry!.markNeedsBuild();
      return;
    }
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;
    _entry = OverlayEntry(builder: (ctx) {
      final list = _visible;
      if (list.isEmpty) return const SizedBox.shrink();
      final a = list.first;
      return Positioned(
        top: 64,
        left: 0,
        right: 0,
        child: Center(
          child: Material(
            color: Colors.transparent,
            child: Container(
              constraints: const BoxConstraints(maxWidth: 620),
              margin: const EdgeInsets.symmetric(horizontal: 12),
              padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
              decoration: BoxDecoration(
                color: const Color(0xFFC81E1E),
                borderRadius: BorderRadius.circular(10),
                boxShadow: [
                  BoxShadow(
                      color: Colors.black.withOpacity(0.25),
                      blurRadius: 16,
                      offset: const Offset(0, 4))
                ],
              ),
              child: Row(children: [
                const Icon(Icons.warning_amber_rounded,
                    color: Colors.white, size: 26),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'SOS · ${a['user_name'] ?? 'Driver'}${(a['vehicle_reg'] ?? '') != '' ? ' · ${a['vehicle_reg']}' : ''}'
                    '${list.length > 1 ? '  (+${list.length - 1} more)' : ''}',
                    style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w800,
                        fontSize: 15),
                  ),
                ),
                TextButton(
                  style: TextButton.styleFrom(foregroundColor: Colors.white),
                  onPressed: () {
                    for (final r in list) {
                      _hidden.add('${r['id']}');
                    }
                    _sync();
                    GoRouter.of(context).go('/fleet');
                  },
                  child: const Text('Open'),
                ),
                IconButton(
                  icon: const Icon(Icons.close, color: Colors.white, size: 18),
                  onPressed: () {
                    for (final r in list) {
                      _hidden.add('${r['id']}');
                    }
                    _sync();
                  },
                ),
              ]),
            ),
          ),
        ),
      );
    });
    overlay.insert(_entry!);
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
