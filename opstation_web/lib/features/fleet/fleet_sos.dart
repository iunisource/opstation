// ignore_for_file: avoid_web_libraries_in_flutter
import 'dart:async';
import 'dart:html' as html;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_theme.dart';
import '../../core/utils/friendly_error.dart';
import '../auth/auth_controller.dart';
import 'fleet_common.dart';
import 'fleet_issues.dart' show issueWhen;

/// SOS alerts from drivers (SQL 548): a red banner on the Fleet screen while any is open, and the
/// list of people who are texted / WhatsApped / emailed.

const _red = Color(0xFFC81E1E);

String _channel(dynamic s) => switch ('$s') {
      'sent' => 'sent',
      'partial' => 'partly sent',
      'failed' => 'failed',
      'not_configured' => 'not set up',
      'null' || '' => 'sending…',
      _ => '—',
    };

/// Polls every 20 seconds; renders nothing when there is no open alert (or SQL 548 is not run).
class SosBanner extends ConsumerStatefulWidget {
  const SosBanner({super.key});

  @override
  ConsumerState<SosBanner> createState() => _SosBannerState();
}

class _SosBannerState extends ConsumerState<SosBanner> {
  List<Map<String, dynamic>> _open = [];
  Timer? _t;

  @override
  void initState() {
    super.initState();
    _load();
    _t = Timer.periodic(const Duration(seconds: 20), (_) => _load());
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final org = ref.read(currentUserProvider)?.orgId;
    if (org == null) return;
    try {
      final r = await fleetDb
          .from('sos_alerts')
          .select()
          .eq('org_id', org)
          .eq('is_test', false)
          .neq('status', 'safe')
          .gte(
              'created_at',
              DateTime.now()
                  .toUtc()
                  .subtract(const Duration(hours: 48))
                  .toIso8601String())
          .order('created_at', ascending: false);
      if (mounted)
        setState(() => _open = List<Map<String, dynamic>>.from(r as List));
    } catch (_) {/* before SQL 548 */}
  }

  Future<void> _ack(Map<String, dynamic> a) async {
    try {
      await fleetDb.from('sos_alerts').update({
        'status': 'acknowledged',
        'acknowledged_by': ref.read(currentUserProvider)?.name,
        'acknowledged_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', a['id']);
      await _load();
    } catch (e) {
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(friendlyError('Could not save', e))));
    }
  }

  /// The alert is over: the driver is safe / the matter is settled.
  Future<void> _close(Map<String, dynamic> a) async {
    try {
      await fleetDb.from('sos_alerts').update({
        'status': 'safe',
        'safe_at': DateTime.now().toUtc().toIso8601String(),
      }).eq('id', a['id']);
      await _load();
      ref.invalidate(fleetAttentionCountProvider);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('Could not save', e))));
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_open.isEmpty) return const SizedBox.shrink();
    return Column(children: [
      for (final a in _open)
        Container(
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
              color: _red, borderRadius: BorderRadius.circular(12)),
          child: Row(children: [
            const Icon(Icons.warning_amber_rounded,
                color: Colors.white, size: 30),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'SOS · ${a['user_name'] ?? 'Driver'}${(a['vehicle_reg'] ?? '') != '' ? ' · ${a['vehicle_reg']}' : ''}',
                      style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w800,
                          fontSize: 16),
                    ),
                    Text(
                      '${issueWhen(a['created_at'])} · SMS ${_channel(a['sms_status'])} · WhatsApp ${_channel(a['wa_status'])} · Email ${_channel(a['email_status'])}'
                      '${a['status'] == 'acknowledged' ? ' · Acknowledged by ${a['acknowledged_by'] ?? ''}' : ''}',
                      style: const TextStyle(color: Colors.white, fontSize: 12),
                    ),
                  ]),
            ),
            if (a['lat'] != null)
              TextButton(
                style: TextButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: Colors.white)),
                onPressed: () => html.window.open(
                    'https://www.google.com/maps?q=${a['lat']},${a['lng']}',
                    '_blank'),
                child: const Text('Open map'),
              ),
            if (a['lat'] != null)
              Builder(builder: (ctx) => TextButton.icon(
                style: TextButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: Colors.white)),
                icon: const Icon(Icons.copy, size: 16),
                onPressed: () async {
                  try {
                    await html.window.navigator.clipboard
                        ?.writeText('https://www.google.com/maps?q=${a['lat']},${a['lng']}');
                    if (ctx.mounted) {
                      ScaffoldMessenger.of(ctx).showSnackBar(
                          const SnackBar(content: Text('Location link copied')));
                    }
                  } catch (_) {}
                },
                label: const Text('Copy location'),
              )),
            const SizedBox(width: 8),
            if (a['status'] == 'open')
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.white, foregroundColor: _red),
                onPressed: () => _ack(a),
                child: const Text('Acknowledge'),
              ),
          ]),
        ),
    ]);
  }
}

Future<void> showSosContacts(BuildContext context) => showDialog<void>(
    context: context, builder: (_) => const _SosContactsDialog());

class _SosContactsDialog extends ConsumerStatefulWidget {
  const _SosContactsDialog();

  @override
  ConsumerState<_SosContactsDialog> createState() => _SosContactsDialogState();
}

class _SosContactsDialogState extends ConsumerState<_SosContactsDialog> {
  List<Map<String, dynamic>> _rows = [];
  bool _loading = true;
  bool _missing = false;
  String? _msg;

  String? get _org => ref.read(currentUserProvider)?.orgId;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final org = _org;
    if (org == null) return;
    try {
      final r = await fleetDb
          .from('sos_contacts')
          .select()
          .eq('org_id', org)
          .order('created_at');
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

  Future<void> _set(Map<String, dynamic> c, Map<String, dynamic> patch) async {
    try {
      await fleetDb.from('sos_contacts').update(patch).eq('id', c['id']);
      await _load();
    } catch (e) {
      setState(() => _msg = friendlyError('Could not save', e));
    }
  }

  Future<void> _add() async {
    final name = TextEditingController(),
        phone = TextEditingController(),
        email = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Add SOS contact'),
        content: SizedBox(
          width: 340,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(
                controller: name,
                decoration: const InputDecoration(labelText: 'Name')),
            TextField(
                controller: phone,
                decoration: const InputDecoration(
                    labelText: 'Mobile (for SMS / WhatsApp)',
                    hintText: '03xx xxxxxxx')),
            TextField(
                controller: email,
                decoration: const InputDecoration(labelText: 'Email')),
          ]),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          ElevatedButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Add')),
        ],
      ),
    );
    if (ok != true ||
        name.text.trim().isEmpty ||
        (phone.text.trim().isEmpty && email.text.trim().isEmpty)) return;
    try {
      await fleetDb.from('sos_contacts').insert({
        'org_id': _org,
        'name': name.text.trim(),
        'phone': phone.text.trim().isEmpty ? null : phone.text.trim(),
        'email': email.text.trim().isEmpty ? null : email.text.trim(),
      });
      await _load();
    } catch (e) {
      setState(() => _msg = friendlyError('Could not save', e));
    }
  }

  /// A test alert: goes through the same function, marked TEST, and does not raise the banner.
  Future<void> _test() async {
    setState(() => _msg = 'Sending a test message…');
    try {
      final id = 'sos_test_${DateTime.now().microsecondsSinceEpoch}';
      await fleetDb.rpc('sos_raise', params: {
        'p_id': id,
        'p_vehicle_id': null,
        'p_vehicle_reg': null,
        'p_lat': null,
        'p_lng': null,
        'p_acc': null,
        'p_at': DateTime.now().toUtc().toIso8601String(),
        'p_test': true,
      });
      final r =
          await fleetDb.functions.invoke('sos-notify', body: {'alert_id': id});
      final d = r.data is Map ? r.data as Map : const {};
      setState(() => _msg =
          'Test sent. SMS ${_channel(d['sms'])}, WhatsApp ${_channel(d['wa'])}, Email ${_channel(d['email'])}.');
    } catch (e) {
      setState(() => _msg = friendlyError('Test failed', e));
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget sw(Map<String, dynamic> c, String col) => Switch(
          value: c[col] == true,
          onChanged: (v) => _set(c, {col: v}),
        );
    return AlertDialog(
      title: const Text('SOS contacts'),
      content: SizedBox(
        width: 640,
        child: _loading
            ? const SizedBox(
                height: 120, child: Center(child: CircularProgressIndicator()))
            : _missing
                ? const Text('Run SQL 548 first.')
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                        const Text(
                          'When a driver holds the SOS button, these people get a message with his name, vehicle and live location.',
                          style: TextStyle(
                              fontSize: 12.5, color: AppTheme.textSecondary),
                        ),
                        const SizedBox(height: 10),
                        if (_rows.isEmpty)
                          const Padding(
                              padding: EdgeInsets.all(12),
                              child: Text('No contacts yet.'))
                        else
                          Flexible(
                            child: SingleChildScrollView(
                              child: Table(
                                defaultVerticalAlignment:
                                    TableCellVerticalAlignment.middle,
                                columnWidths: const {
                                  0: FlexColumnWidth(3),
                                  1: FixedColumnWidth(64),
                                  2: FixedColumnWidth(84),
                                  3: FixedColumnWidth(64),
                                  4: FixedColumnWidth(40)
                                },
                                children: [
                                  const TableRow(children: [
                                    Text('Who',
                                        style: TextStyle(
                                            fontWeight: FontWeight.w700)),
                                    Text('SMS',
                                        style: TextStyle(
                                            fontWeight: FontWeight.w700)),
                                    Text('WhatsApp',
                                        style: TextStyle(
                                            fontWeight: FontWeight.w700)),
                                    Text('Email',
                                        style: TextStyle(
                                            fontWeight: FontWeight.w700)),
                                    SizedBox(),
                                  ]),
                                  for (final c in _rows)
                                    TableRow(children: [
                                      Padding(
                                        padding: const EdgeInsets.symmetric(
                                            vertical: 6),
                                        child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text('${c['name']}',
                                                  style: const TextStyle(
                                                      fontWeight:
                                                          FontWeight.w700)),
                                              Text(
                                                  [
                                                    if ((c['phone'] ?? '') !=
                                                        '')
                                                      c['phone'],
                                                    if ((c['email'] ?? '') !=
                                                        '')
                                                      c['email']
                                                  ].join(' · '),
                                                  style: const TextStyle(
                                                      fontSize: 11.5,
                                                      color: AppTheme
                                                          .textSecondary)),
                                            ]),
                                      ),
                                      sw(c, 'by_sms'),
                                      sw(c, 'by_whatsapp'),
                                      sw(c, 'by_email'),
                                      IconButton(
                                        icon: const Icon(Icons.delete_outline,
                                            size: 18),
                                        onPressed: () async {
                                          await fleetDb
                                              .from('sos_contacts')
                                              .delete()
                                              .eq('id', c['id']);
                                          await _load();
                                        },
                                      ),
                                    ]),
                                ],
                              ),
                            ),
                          ),
                        if (_msg != null)
                          Padding(
                              padding: const EdgeInsets.only(top: 10),
                              child: Text(_msg!,
                                  style: const TextStyle(fontSize: 12.5))),
                      ]),
      ),
      actions: [
        TextButton(
            onPressed: _rows.isEmpty ? null : _test,
            child: const Text('Send a test message')),
        OutlinedButton.icon(
            onPressed: _missing ? null : _add,
            icon: const Icon(Icons.add, size: 16),
            label: const Text('Add contact')),
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close')),
      ],
    );
  }
}
