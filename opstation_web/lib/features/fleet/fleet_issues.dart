// ignore_for_file: avoid_web_libraries_in_flutter
import 'dart:html' as html;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../core/theme/app_theme.dart';
import '../../core/utils/friendly_error.dart';
import '../auth/auth_controller.dart';
import 'fleet_common.dart';

/// Vehicle issues reported by drivers from the phone app (SQL 548: fleet_issues).

const _catLabels = {
  'brakes': 'Brakes',
  'tyre': 'Tyre',
  'engine': 'Engine',
  'fluids': 'Oil / water',
  'battery': 'Battery',
  'lights': 'Lights',
  'accident': 'Accident',
  'body': 'AC / body',
  'other': 'Other',
};

String issueCategory(dynamic c) => _catLabels['$c'] ?? '$c';

String issueSeverityLabel(dynamic s) => switch ('$s') {
      'cannot_drive' => 'Cannot drive',
      'repair_soon' => 'Repair soon',
      _ => 'Can drive',
    };

Color issueColor(dynamic s) => switch ('$s') {
      'cannot_drive' => const Color(0xFFDC2626),
      'repair_soon' => const Color(0xFFD97706),
      _ => const Color(0xFF475569),
    };

int _rank(dynamic s) => switch ('$s') {
      'cannot_drive' => 0,
      'repair_soon' => 1,
      _ => 2,
    };

/// The most serious open issue first.
List<Map<String, dynamic>> sortIssues(List<Map<String, dynamic>> l) => [...l]
  ..sort((a, b) => _rank(a['severity']).compareTo(_rank(b['severity'])));

String issueWhen(dynamic v) {
  final d = DateTime.tryParse('$v')?.toLocal();
  return d == null ? '' : DateFormat('d MMM, HH:mm').format(d);
}

/// A small coloured pill: "Cannot drive · Brakes".
class IssuePill extends StatelessWidget {
  final Map<String, dynamic> issue;
  const IssuePill(this.issue, {super.key});

  @override
  Widget build(BuildContext context) {
    final c = issueColor(issue['severity']);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
          color: c.withOpacity(0.12), borderRadius: BorderRadius.circular(999)),
      child: Text(
          '${issueSeverityLabel(issue['severity'])} · ${issueCategory(issue['category'])}',
          style:
              TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: c)),
    );
  }
}

/// The "Driver reports" tab of a vehicle: its issues, open first, with "Mark resolved".
class FleetIssuesList extends ConsumerStatefulWidget {
  final String vehicleId;
  final VoidCallback onChanged;
  const FleetIssuesList(
      {super.key, required this.vehicleId, required this.onChanged});

  @override
  ConsumerState<FleetIssuesList> createState() => _FleetIssuesListState();
}

class _FleetIssuesListState extends ConsumerState<FleetIssuesList> {
  List<Map<String, dynamic>> _rows = [];
  bool _loading = true;
  bool _missing = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final r = await fleetDb
          .from('fleet_issues')
          .select()
          .eq('vehicle_id', widget.vehicleId)
          .order('created_at', ascending: false)
          .limit(100);
      if (mounted)
        setState(() {
          _rows = List<Map<String, dynamic>>.from(r as List);
          _loading = false;
        });
    } catch (_) {
      if (mounted)
        setState(() {
          _loading = false;
          _missing = true;
        });
    }
  }

  Future<void> _resolve(Map<String, dynamic> i) async {
    if (await resolveIssue(context, ref, i)) {
      await _load();
      widget.onChanged();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_missing) {
      return const Center(
          child: Text('Run SQL 548 to turn on driver reports.',
              style: TextStyle(color: AppTheme.textSecondary)));
    }
    if (_rows.isEmpty) {
      return const Center(
          child: Text('No issues reported by drivers.',
              style: TextStyle(color: AppTheme.textSecondary)));
    }
    return ListView(padding: const EdgeInsets.all(14), children: [
      for (final i in _rows)
        Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
                color: i['status'] == 'open'
                    ? issueColor(i['severity'])
                    : AppTheme.border),
          ),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if ((i['photo_url'] ?? '') != '')
              Padding(
                padding: const EdgeInsets.only(right: 12),
                child: InkWell(
                  onTap: () => html.window.open('${i['photo_url']}', '_blank'),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: Image.network('${i['photo_url']}',
                        width: 64,
                        height: 64,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) =>
                            const SizedBox(width: 64, height: 64)),
                  ),
                ),
              ),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                        spacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          IssuePill(i),
                          Text(
                              '${i['driver_name'] ?? 'Driver'} · ${issueWhen(i['created_at'])}',
                              style: const TextStyle(
                                  fontSize: 11.5,
                                  color: AppTheme.textSecondary)),
                        ]),
                    if ((i['note'] ?? '') != '')
                      Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text('${i['note']}',
                              style: const TextStyle(fontSize: 13))),
                    if (i['lat'] != null)
                      TextButton(
                        style: TextButton.styleFrom(
                            padding: EdgeInsets.zero,
                            minimumSize: const Size(0, 24)),
                        onPressed: () => html.window.open(
                            'https://www.google.com/maps?q=${i['lat']},${i['lng']}',
                            '_blank'),
                        child: const Text('Where it was reported',
                            style: TextStyle(fontSize: 12)),
                      ),
                    if (i['status'] == 'resolved')
                      Text(
                        'Resolved ${issueWhen(i['resolved_at'])}${(i['resolved_by_name'] ?? '') != '' ? ' by ${i['resolved_by_name']}' : ''}'
                        '${(i['resolve_note'] ?? '') != '' ? ' · ${i['resolve_note']}' : ''}',
                        style: const TextStyle(
                            fontSize: 11.5, color: Color(0xFF047857)),
                      ),
                  ]),
            ),
            if (i['status'] == 'open')
              OutlinedButton(
                  onPressed: () => _resolve(i),
                  child: const Text('Mark resolved')),
          ]),
        ),
    ]);
  }
}

/// Asks what was done and marks the driver's report resolved. True when it was saved.
Future<bool> resolveIssue(
    BuildContext context, WidgetRef ref, Map<String, dynamic> i) async {
  final ctl = TextEditingController();
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Mark resolved'),
      content: TextField(
          controller: ctl,
          decoration:
              const InputDecoration(hintText: 'What was done (optional)')),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel')),
        ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Resolved')),
      ],
    ),
  );
  if (ok != true) return false;
  try {
    await fleetDb.from('fleet_issues').update({
      'status': 'resolved',
      'resolved_at': DateTime.now().toUtc().toIso8601String(),
      'resolved_by_name': ref.read(currentUserProvider)?.name,
      'resolve_note': ctl.text.trim().isEmpty ? null : ctl.text.trim(),
    }).eq('id', i['id']);
    ref.invalidate(fleetAttentionCountProvider);
    return true;
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(friendlyError('Could not save', e))));
    }
    return false;
  }
}

/// Every open driver report on the Fleet screen (also the ones with no vehicle picked), each with
/// "Mark resolved". This is where they are settled.
class OpenIssuesPanel extends ConsumerWidget {
  final List<Map<String, dynamic>> issues;
  final VoidCallback onChanged;
  final void Function(String vehicleId) onOpenVehicle;
  const OpenIssuesPanel(
      {super.key,
      required this.issues,
      required this.onChanged,
      required this.onOpenVehicle});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (issues.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      constraints: const BoxConstraints(maxHeight: 230),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFDC2626).withOpacity(0.5)),
      ),
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.all(10),
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 6),
            child: Text('Open driver reports (${issues.length})',
                style: const TextStyle(fontWeight: FontWeight.w800)),
          ),
          for (final i in issues)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(children: [
                IssuePill(i),
                const SizedBox(width: 10),
                Expanded(
                  child: InkWell(
                    onTap: i['vehicle_id'] == null
                        ? null
                        : () => onOpenVehicle('${i['vehicle_id']}'),
                    child: Text(
                      '${(i['vehicle_reg'] ?? '') != '' ? i['vehicle_reg'] : 'No vehicle picked'} · ${i['driver_name'] ?? 'Driver'} · ${issueWhen(i['created_at'])}'
                      '${(i['note'] ?? '') != '' ? ' · ${i['note']}' : ''}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12.5),
                    ),
                  ),
                ),
                OutlinedButton(
                  onPressed: () async {
                    if (await resolveIssue(context, ref, i)) onChanged();
                  },
                  child: const Text('Mark resolved'),
                ),
              ]),
            ),
        ],
      ),
    );
  }
}
