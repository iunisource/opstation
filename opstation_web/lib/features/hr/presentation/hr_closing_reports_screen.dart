import 'package:excel/excel.dart' as xls;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';
import '../../auth/auth_controller.dart';

/// HR → Closing reports (SQL 561): the end-of-day reports staff send from the attendance
/// button, one day at a time, with who sent nothing. Admins always see it; other people
/// can be added as reviewers from this screen's settings (gear).
class HrClosingReportsScreen extends ConsumerStatefulWidget {
  const HrClosingReportsScreen({super.key});
  @override
  ConsumerState<HrClosingReportsScreen> createState() => _HrClosingReportsScreenState();
}

class _HrClosingReportsScreenState extends ConsumerState<HrClosingReportsScreen> {
  DateTime _day = DateTime.now();
  bool _loading = true;
  String? _error;
  List<Map<String, dynamic>> _reports = [];
  List<Map<String, dynamic>> _missing = [];
  final _search = TextEditingController();

  String get _dayStr => DateFormat('yyyy-MM-dd').format(_day);
  String? get _orgId => ref.read(currentUserProvider)?.orgId;

  @override
  void initState() {
    super.initState();
    _search.addListener(() => setState(() {}));
    _load();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final org = _orgId;
    if (org == null) return;
    setState(() { _loading = true; _error = null; });
    try {
      final r = await Supabase.instance.client.rpc('closing_reports_day', params: {'p_org': org, 'p_day': _dayStr});
      final m = Map<String, dynamic>.from(r as Map);
      if (!mounted) return;
      setState(() {
        _reports = List<Map<String, dynamic>>.from((m['reports'] as List).map((e) => Map<String, dynamic>.from(e as Map)));
        _missing = List<Map<String, dynamic>>.from((m['missing'] as List).map((e) => Map<String, dynamic>.from(e as Map)));
        _loading = false;
      });
    } catch (e) {
      if (mounted) setState(() { _error = friendlyError('Could not load closing reports', e); _loading = false; });
    }
  }

  Future<void> _pickDay() async {
    final d = await showDatePicker(
        context: context, initialDate: _day, firstDate: DateTime(2025), lastDate: DateTime.now().add(const Duration(days: 1)));
    if (d != null) { setState(() => _day = d); _load(); }
  }

  void _shift(int days) {
    setState(() => _day = _day.add(Duration(days: days)));
    _load();
  }

  String _time(dynamic v) {
    final t = DateTime.tryParse('$v')?.toLocal();
    return t == null ? '' : DateFormat('h:mm a').format(t);
  }

  static const _statusLabel = {'done': 'Done', 'partly': 'Partly', 'pending': 'Pending'};

  void _export() {
    try {
      final excel = xls.Excel.createExcel();
      final sheet = excel['Closing reports'];
      final def = excel.getDefaultSheet();
      if (def != null && def != 'Closing reports') excel.delete(def);
      sheet.appendRow([for (final h in ['Date', 'Employee', 'Status', 'Sent at', 'Task', 'Hours', 'Task status', 'Summary', 'Pending / stuck', 'Plan for tomorrow']) xls.TextCellValue(h)]);
      for (final r in _reports) {
        final tasks = (r['tasks'] as List? ?? const []);
        final base = [_dayStr, '${r['user_name'] ?? ''}', 'Sent', _time(r['submitted_at'])];
        final tail = ['${r['note'] ?? ''}', '${r['pending'] ?? ''}', '${r['tomorrow'] ?? ''}'];
        if (tasks.isEmpty) {
          sheet.appendRow([for (final c in [...base, '', '', '', ...tail]) xls.TextCellValue(c)]);
        }
        for (final t in tasks) {
          sheet.appendRow([
            for (final c in [...base, '${t['task'] ?? ''}', '${t['hours'] ?? ''}', _statusLabel['${t['status']}'] ?? '', ...tail]) xls.TextCellValue(c),
          ]);
        }
      }
      for (final m in _missing) {
        sheet.appendRow([for (final c in [_dayStr, '${m['name'] ?? ''}', 'Missing', '', '', '', '', '', '', '']) xls.TextCellValue(c)]);
      }
      excel.save(fileName: 'closing-reports-$_dayStr.xlsx');
    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('Export failed', e))));
    }
  }

  @override
  Widget build(BuildContext context) {
    final q = _search.text.trim().toLowerCase();
    final reports = [for (final r in _reports) if (q.isEmpty || '${r['user_name'] ?? ''}'.toLowerCase().contains(q)) r];
    final missing = [for (final m in _missing) if (q.isEmpty || '${m['name'] ?? ''}'.toLowerCase().contains(q)) m];
    return Container(
      color: AppTheme.background,
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 980),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Wrap(spacing: 10, runSpacing: 10, crossAxisAlignment: WrapCrossAlignment.center, children: [
                const Text('Closing reports', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800)),
                IconButton(tooltip: 'Previous day', icon: const Icon(Icons.chevron_left), onPressed: () => _shift(-1)),
                OutlinedButton.icon(
                  onPressed: _pickDay,
                  icon: const Icon(Icons.calendar_today_outlined, size: 16),
                  label: Text(DateFormat('EEE, d MMM y').format(_day)),
                ),
                IconButton(tooltip: 'Next day', icon: const Icon(Icons.chevron_right), onPressed: () => _shift(1)),
                SizedBox(
                  width: 220,
                  child: TextField(
                    controller: _search,
                    decoration: const InputDecoration(hintText: 'Search person', prefixIcon: Icon(Icons.search, size: 18), isDense: true, border: OutlineInputBorder()),
                  ),
                ),
                OutlinedButton.icon(onPressed: _loading ? null : _export, icon: const Icon(Icons.grid_on_outlined, size: 16), label: const Text('Excel')),
              ]),
              const SizedBox(height: 16),
              if (_loading)
                const Padding(padding: EdgeInsets.all(40), child: Center(child: CircularProgressIndicator()))
              else if (_error != null)
                Text(_error!, style: const TextStyle(color: AppTheme.danger))
              else ...[
                Row(children: [
                  _chip('${_reports.length} sent', const Color(0xFF047857), const Color(0xFFECFDF5)),
                  const SizedBox(width: 8),
                  _chip('${_missing.length} missing', _missing.isEmpty ? AppTheme.textSecondary : const Color(0xFFB91C1C),
                      _missing.isEmpty ? const Color(0xFFF1F5F9) : const Color(0xFFFEF2F2)),
                ]),
                const SizedBox(height: 14),
                if (missing.isNotEmpty) ...[
                  const Text('Missing', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: Color(0xFFB91C1C))),
                  const SizedBox(height: 6),
                  Wrap(spacing: 8, runSpacing: 6, children: [
                    for (final m in missing) _chip('${m['name'] ?? ''}', const Color(0xFFB91C1C), const Color(0xFFFEF2F2)),
                  ]),
                  const SizedBox(height: 18),
                ],
                if (reports.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 20),
                    child: Text('No reports sent for this day.', style: TextStyle(color: AppTheme.textSecondary)),
                  ),
                for (final r in reports) _reportCard(r),
              ],
            ]),
          ),
        ),
      ),
    );
  }

  Widget _chip(String t, Color fg, Color bg) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(999)),
        child: Text(t, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: fg)),
      );

  Widget _reportCard(Map<String, dynamic> r) {
    final tasks = (r['tasks'] as List? ?? const []);
    double hours = 0;
    for (final t in tasks) { hours += (t['hours'] as num?)?.toDouble() ?? 0; }
    final edited = '${r['updated_at']}' != '${r['submitted_at']}';
    Widget block(String title, String? body) => (body == null || body.trim().isEmpty)
        ? const SizedBox.shrink()
        : Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.textSecondary)),
              const SizedBox(height: 3),
              Text(body, style: const TextStyle(fontSize: 13.5, height: 1.4)),
            ]),
          );
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12), border: Border.all(color: AppTheme.border)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: Text('${r['user_name'] ?? ''}', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800))),
          Text('Sent ${_time(r['submitted_at'])}${edited ? ' · edited ${_time(r['updated_at'])}' : ''}',
              style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
        ]),
        if (tasks.isNotEmpty) ...[
          const SizedBox(height: 10),
          for (final t in tasks)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(children: [
                Expanded(child: Text('${t['task'] ?? ''}', style: const TextStyle(fontSize: 13.5))),
                SizedBox(width: 60, child: Text(t['hours'] == null ? '' : '${t['hours']} h', style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary))),
                SizedBox(
                  width: 70,
                  child: Text(_statusLabel['${t['status']}'] ?? '',
                      style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700,
                          color: t['status'] == 'done' ? const Color(0xFF047857) : t['status'] == 'partly' ? const Color(0xFFB45309) : const Color(0xFF64748B))),
                ),
              ]),
            ),
          if (hours > 0)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text('${hours.toStringAsFixed(hours.truncateToDouble() == hours ? 0 : 1)} h logged',
                  style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
            ),
        ],
        block('Summary', r['note'] as String?),
        block('Pending or stuck', r['pending'] as String?),
        block('Plan for tomorrow', r['tomorrow'] as String?),
      ]),
    );
  }
}
