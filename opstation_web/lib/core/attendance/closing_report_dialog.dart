import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../theme/app_theme.dart';
import '../utils/friendly_error.dart';

/// Closing report (SQL 561): the end-of-day report desk staff send from the attendance
/// button. Settings live in Admin Settings → "Closing report".
class ClosingReportConfig {
  final bool applies; // switched on and this user is on the list
  final bool required; // Check out waits for the report
  const ClosingReportConfig(this.applies, this.required);
  static const off = ClosingReportConfig(false, false);
}

Future<ClosingReportConfig> loadClosingReportConfig(String orgId, String userId) async {
  try {
    final rows = await Supabase.instance.client
        .from('app_config')
        .select('key, value, branch_id')
        .eq('org_id', orgId)
        .inFilter('key', ['org.closing_report_enabled', 'org.closing_report_users', 'org.closing_report_mode']);
    final m = <String, String>{};
    for (final r in rows as List) {
      if (r['branch_id'] != null) continue;
      m['${r['key']}'] = '${r['value'] ?? ''}'.trim();
    }
    if (m['org.closing_report_enabled'] != 'true') return ClosingReportConfig.off;
    final ids = (m['org.closing_report_users'] ?? '').split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
    if (!ids.contains(userId)) return ClosingReportConfig.off;
    return ClosingReportConfig(true, m['org.closing_report_mode'] == 'required');
  } catch (_) {
    return ClosingReportConfig.off;
  }
}

/// My report for [day] (company day, yyyy-mm-dd), or null if none yet.
Future<Map<String, dynamic>?> loadMyClosingReport(String orgId, String day) async {
  try {
    final r = await Supabase.instance.client.rpc('closing_report_mine', params: {'p_org': orgId, 'p_day': day});
    return r is Map ? Map<String, dynamic>.from(r) : null;
  } catch (_) {
    return null;
  }
}

/// Opens the form. Returns true if the report was submitted.
Future<bool> showClosingReportDialog(BuildContext context,
    {required String orgId, required String day, required String name, bool mustSubmit = false}) async {
  final mine = await loadMyClosingReport(orgId, day);
  if (!context.mounted) return false;
  final ok = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _ClosingReportDialog(orgId: orgId, day: day, name: name, existing: mine, mustSubmit: mustSubmit),
  );
  return ok == true;
}

class _TaskRow {
  final task = TextEditingController();
  final hours = TextEditingController();
  String status = 'done';
  void dispose() { task.dispose(); hours.dispose(); }
}

class _ClosingReportDialog extends StatefulWidget {
  final String orgId, day, name;
  final Map<String, dynamic>? existing;
  final bool mustSubmit;
  const _ClosingReportDialog({required this.orgId, required this.day, required this.name, this.existing, required this.mustSubmit});
  @override
  State<_ClosingReportDialog> createState() => _ClosingReportDialogState();
}

class _ClosingReportDialogState extends State<_ClosingReportDialog> {
  final List<_TaskRow> _rows = [];
  final _pending = TextEditingController();
  final _tomorrow = TextEditingController();
  final _note = TextEditingController();
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    if (e != null) {
      for (final t in (e['tasks'] as List? ?? const [])) {
        final r = _TaskRow();
        r.task.text = '${t['task'] ?? ''}';
        final h = t['hours'];
        r.hours.text = h == null ? '' : '$h';
        final st = '${t['status'] ?? 'done'}';
        r.status = const ['done', 'partly', 'pending'].contains(st) ? st : 'done';
        _rows.add(r);
      }
      _pending.text = '${e['pending'] ?? ''}';
      _tomorrow.text = '${e['tomorrow'] ?? ''}';
      _note.text = '${e['note'] ?? ''}';
    }
    if (_rows.isEmpty) _rows.add(_TaskRow());
  }

  @override
  void dispose() {
    for (final r in _rows) { r.dispose(); }
    _pending.dispose();
    _tomorrow.dispose();
    _note.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final tasks = <Map<String, dynamic>>[];
    for (final r in _rows) {
      final t = r.task.text.trim();
      if (t.isEmpty) continue;
      final h = double.tryParse(r.hours.text.trim());
      tasks.add({'task': t, 'hours': h, 'status': r.status});
    }
    if (tasks.isEmpty && _note.text.trim().isEmpty) {
      setState(() => _error = 'Add at least one task, or write a note.');
      return;
    }
    setState(() { _saving = true; _error = null; });
    try {
      await Supabase.instance.client.rpc('closing_report_save', params: {
        'p_org': widget.orgId,
        'p_day': widget.day,
        'p_tasks': tasks,
        'p_pending': _pending.text,
        'p_tomorrow': _tomorrow.text,
        'p_note': _note.text,
      });
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) setState(() { _saving = false; _error = friendlyError('Could not send the report', e); });
    }
  }

  InputDecoration _dec(String hint) => InputDecoration(
        hintText: hint,
        isDense: true,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      );

  Widget _label(String t) => Padding(
        padding: const EdgeInsets.only(bottom: 6, top: 14),
        child: Text(t, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
      );

  @override
  Widget build(BuildContext context) {
    final editing = widget.existing != null;
    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640, maxHeight: 700),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(22, 20, 22, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(child: Text(editing ? 'Edit closing report' : 'Closing report',
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800))),
              Text('${widget.day} · ${widget.name}', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
            ]),
            if (widget.mustSubmit)
              const Padding(
                padding: EdgeInsets.only(top: 6),
                child: Text('Send this to finish checking out.', style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
              ),
            Flexible(
              child: SingleChildScrollView(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  _label('What did you work on today?'),
                  for (var i = 0; i < _rows.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(children: [
                        Expanded(child: TextField(controller: _rows[i].task, decoration: _dec('Task, e.g. Posted 14 purchase invoices'))),
                        const SizedBox(width: 8),
                        SizedBox(width: 70, child: TextField(
                          controller: _rows[i].hours,
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          decoration: _dec('Hours'))),
                        const SizedBox(width: 8),
                        SizedBox(
                          width: 104,
                          child: DropdownButtonFormField<String>(
                            value: _rows[i].status,
                            isDense: true,
                            decoration: _dec(''),
                            items: const [
                              DropdownMenuItem(value: 'done', child: Text('Done')),
                              DropdownMenuItem(value: 'partly', child: Text('Partly')),
                              DropdownMenuItem(value: 'pending', child: Text('Pending')),
                            ],
                            onChanged: (v) => setState(() => _rows[i].status = v ?? 'done'),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Remove',
                          icon: const Icon(Icons.close, size: 18),
                          onPressed: _rows.length <= 1 ? null : () => setState(() => _rows.removeAt(i).dispose()),
                        ),
                      ]),
                    ),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: () => setState(() => _rows.add(_TaskRow())),
                      icon: const Icon(Icons.add, size: 16),
                      label: const Text('Add task'),
                    ),
                  ),
                  _label('Summary in your own words (optional if you listed tasks)'),
                  TextField(controller: _note, minLines: 3, maxLines: 6, decoration: _dec('Write about your day, anything your manager should know')),
                  _label('Pending or stuck (optional) — anything you could not finish, or are waiting on someone for'),
                  TextField(controller: _pending, minLines: 2, maxLines: 4, decoration: _dec('e.g. Waiting on Multan branch for 3 GRN copies')),
                  _label('Plan for tomorrow (optional)'),
                  TextField(controller: _tomorrow, minLines: 2, maxLines: 4, decoration: _dec('e.g. Finish reconciliation, start month-end checks')),
                ]),
              ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_error!, style: const TextStyle(fontSize: 12.5, color: AppTheme.danger)),
              ),
            const SizedBox(height: 12),
            Row(mainAxisAlignment: MainAxisAlignment.end, children: [
              TextButton(onPressed: _saving ? null : () => Navigator.pop(context, false), child: Text(widget.mustSubmit ? 'Not now' : 'Cancel')),
              const SizedBox(width: 8),
              ElevatedButton(
                onPressed: _saving ? null : _submit,
                child: Text(_saving ? 'Sending…' : (editing ? 'Update report' : 'Send report')),
              ),
            ]),
          ]),
        ),
      ),
    );
  }
}
