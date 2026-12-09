import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../core/search/text_search.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';
import '../../auth/auth_controller.dart';
import 'time_in_market.dart';
import 'time_in_market_pdf.dart';

/// Operations → Time in Market: each salesperson's / driver's day from
/// route (delivery) start and end and the time of every visit (drop).
class TimeInMarketScreen extends ConsumerStatefulWidget {
  const TimeInMarketScreen({super.key});
  @override
  ConsumerState<TimeInMarketScreen> createState() => _State();
}

class _State extends ConsumerState<TimeInMarketScreen> {
  DateTime _from = DateTime.now(), _to = DateTime.now();
  String _role = 'all'; // all | salesperson | driver
  String _query = '';
  bool _loading = true;
  String? _error;
  TimSettings _s = TimSettings.defaults;
  List<TimDay> _days = [];

  String? get _orgId => ref.read(currentUserProvider)?.orgId;
  bool get _isAdmin {
    final r = ref.read(currentUserProvider)?.role;
    return r == WebUserRole.superAdmin || r == WebUserRole.masterAdmin || r == WebUserRole.admin;
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final org = _orgId;
    if (org == null) return;
    setState(() { _loading = true; _error = null; });
    try {
      final settingsFuture = TimSettings.load(org); // loads while the days load
      final days = await loadTimDays(org, _from, _to);
      final s = await settingsFuture;
      if (!mounted) return;
      setState(() { _s = s; _days = days; _loading = false; });
    } catch (e) {
      if (mounted) setState(() { _error = friendlyError('Could not load', e); _loading = false; });
    }
  }

  DateTime _d(DateTime x) => DateTime(x.year, x.month, x.day);
  bool _isRange(DateTime a, DateTime b) => _d(_from) == _d(a) && _d(_to) == _d(b);

  void _quick(String k) {
    final t = _d(DateTime.now());
    final (a, b) = switch (k) {
      'yesterday' => (t.subtract(const Duration(days: 1)), t.subtract(const Duration(days: 1))),
      'week' => (t.subtract(Duration(days: t.weekday - 1)), t),
      _ => (t, t),
    };
    setState(() { _from = a; _to = b; });
    _load();
  }

  Future<void> _pickRange() async {
    final p = await showDateRangePicker(
      context: context, firstDate: DateTime(2024), lastDate: DateTime.now(),
      initialDateRange: DateTimeRange(start: _from, end: _to),
    );
    if (p == null) return;
    setState(() { _from = p.start; _to = p.end; });
    _load();
  }

  List<TimDay> get _visible {
    final q = _query.trim().toLowerCase();
    return _days.where((d) {
      if (_role != 'all' && d.role != _role) return false;
      if (q.isNotEmpty && !matchesQuery('${d.name} ${d.routes.join(' ')}', q)) return false;
      return true;
    }).toList();
  }

  Future<void> _settings() async {
    final ctl = {
      'start': TextEditingController(text: TimSettings.hm(_s.dayStart)),
      'end': TextEditingController(text: TimSettings.hm(_s.dayEnd)),
      'late': TextEditingController(text: TimSettings.hm(_s.lateAfter)),
      'early': TextEditingController(text: TimSettings.hm(_s.earlyBefore)),
      'gap': TextEditingController(text: '${_s.gapMin}'),
      'same': TextEditingController(text: '${_s.sameShopMin}'),
    };
    String? err;
    int? hm(String v) {
      final m = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(v.trim());
      if (m == null) return null;
      final h = int.parse(m.group(1)!), mi = int.parse(m.group(2)!);
      return (h > 23 || mi > 59) ? null : h * 60 + mi;
    }
    final next = await showDialog<TimSettings>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setLocal) {
        Widget f(String k, String label, String hint) => Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: TextField(controller: ctl[k], decoration: InputDecoration(labelText: label, hintText: hint)),
            );
        return AlertDialog(
          title: const Text('Time in Market settings'),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 380),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Row(children: [
                Expanded(child: f('start', 'Working day from', '09:30')),
                const SizedBox(width: 10),
                Expanded(child: f('end', 'to', '17:30')),
              ]),
              f('late', 'Late start if first stop is after', '10:00'),
              f('early', 'Early close if finished before', '17:00'),
              f('gap', 'Flag a gap longer than (minutes)', '45'),
              f('same', 'Same shop marked again within (minutes) = 1 stop', '10'),
              const Align(alignment: Alignment.centerLeft, child: Padding(padding: EdgeInsets.only(bottom: 6),
                  child: Text('0 = count every mark as its own stop. Money and the day list are never merged.',
                      style: TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)))),
              if (err != null) Text(err!, style: const TextStyle(color: AppTheme.danger, fontSize: 12.5)),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
            ElevatedButton(
              onPressed: () {
                final a = hm(ctl['start']!.text), b = hm(ctl['end']!.text), l = hm(ctl['late']!.text),
                    e = hm(ctl['early']!.text), g = int.tryParse(ctl['gap']!.text.trim()),
                    m = int.tryParse(ctl['same']!.text.trim());
                if (a == null || b == null || l == null || e == null) {
                  return setLocal(() => err = 'Enter times like 09:30.');
                }
                if (b <= a) return setLocal(() => err = 'The day must end after it starts.');
                if (g == null || g < 5 || g > 600) return setLocal(() => err = 'Gap must be 5–600 minutes.');
                if (m == null || m < 0 || m > 120) return setLocal(() => err = 'Same-shop window must be 0–120 minutes.');
                Navigator.pop(ctx, TimSettings(a, b, l, e, g, m));
              },
              child: const Text('Save'),
            ),
          ],
        );
      }),
    );
    if (next == null) return;
    try {
      await next.save(_orgId!);
      setState(() => _s = next);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('Could not save', e))));
      }
    }
  }

  String get _rangeLabel => _d(_from) == _d(_to)
      ? DateFormat('d MMM yyyy').format(_from)
      : '${DateFormat('d MMM').format(_from)} – ${DateFormat('d MMM yyyy').format(_to)}';

  Future<void> _print() => printTimDays(_visible, _s,
      orgName: ref.read(currentUserProvider)?.orgName, rangeLabel: _rangeLabel);

  @override
  Widget build(BuildContext context) {
    final list = _visible;
    final s = _s;
    final withStops = list.where((d) => d.visits > 0).toList();
    final avgIn = withStops.isEmpty
        ? Duration.zero
        : Duration(minutes: withStops.fold<int>(0, (a, d) => a + d.inMarket.inMinutes) ~/ withStops.length);
    final avgPh = withStops.isEmpty ? 0.0 : withStops.fold<double>(0, (a, d) => a + d.perHour) / withStops.length;
    final late = list.where((d) => d.lateStart(s)).length;
    final gaps = list.fold<int>(0, (a, d) => a + d.longGapCount(s));
    final early = list.where((d) => d.earlyClose(s)).length;
    Widget chip(String label, bool on, VoidCallback f) => ChoiceChip(label: Text(label), selected: on, onSelected: (_) => f());

    final mobile = context.isMobile;
    // One scroll for the whole page: on a phone the header and figures used to
    // stay fixed and left little room for the list.
    return Container(
      color: AppTheme.background,
      child: SingleChildScrollView(
      padding: context.pagePadding,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(crossAxisAlignment: WrapCrossAlignment.center, spacing: 10, runSpacing: 8, children: [
          Text('Time in Market', style: TextStyle(fontSize: mobile ? 18 : 20, fontWeight: FontWeight.w800)),
          IconButton(tooltip: 'Refresh', onPressed: _loading ? null : _load, icon: const Icon(Icons.refresh, size: 20)),
          if (_isAdmin)
            IconButton(tooltip: 'Settings', onPressed: _settings, icon: const Icon(Icons.tune, size: 20)),
          mobile
              ? IconButton(tooltip: 'Print / PDF', onPressed: _loading || list.isEmpty ? null : _print,
                  icon: const Icon(Icons.print_outlined, size: 20))
              : OutlinedButton.icon(onPressed: _loading || list.isEmpty ? null : _print,
                  icon: const Icon(Icons.print_outlined, size: 16), label: const Text('Print / PDF')),
        ]),
        Text('How each salesperson\'s and driver\'s day was spent · day ${TimSettings.clock(s.dayStart)}–${TimSettings.clock(s.dayEnd)}, '
            'gaps over ${s.gapMin} min flagged',
            style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
          chip('Today', _isRange(DateTime.now(), DateTime.now()), () => _quick('today')),
          chip('Yesterday', _isRange(DateTime.now().subtract(const Duration(days: 1)), DateTime.now().subtract(const Duration(days: 1))),
              () => _quick('yesterday')),
          chip('This week', _isRange(DateTime.now().subtract(Duration(days: DateTime.now().weekday - 1)), DateTime.now()),
              () => _quick('week')),
          OutlinedButton.icon(
            onPressed: _pickRange,
            icon: const Icon(Icons.date_range, size: 16),
            label: Text(_d(_from) == _d(_to)
                ? DateFormat('d MMM yyyy').format(_from)
                : '${DateFormat('d MMM').format(_from)} – ${DateFormat('d MMM yyyy').format(_to)}'),
          ),
          const SizedBox(width: 6),
          chip('All', _role == 'all', () => setState(() => _role = 'all')),
          chip('Salespeople', _role == 'salesperson', () => setState(() => _role = 'salesperson')),
          chip('Drivers', _role == 'driver', () => setState(() => _role = 'driver')),
          SizedBox(
            width: context.isMobile ? double.infinity : 260,
            child: TextField(
              decoration: InputDecoration(isDense: true, prefixIcon: const Icon(Icons.search, size: 18),
                  hintText: 'Search name or route…',
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(8))),
              onChanged: (v) => setState(() => _query = v),
            ),
          ),
        ]),
        const SizedBox(height: 12),
        if (!_loading && _error == null)
          Wrap(spacing: 10, runSpacing: 10, children: [
            _kpi('${list.length}', 'days out (people × days)'),
            _kpi(timDur(avgIn), 'average time in market'),
            _kpi(avgPh.toStringAsFixed(1), 'stops per hour (average)'),
            _kpi(timDur(timAvgPerStop(list, s)), 'average time per stop'),
            _kpi('$late', 'late starts', bad: late > 0),
            _kpi('$gaps', 'long gaps', warn: gaps > 0),
            _kpi('$early', 'closed early', bad: early > 0),
          ]),
        const SizedBox(height: 12),
        if (_loading)
          const Padding(padding: EdgeInsets.all(40), child: Center(child: CircularProgressIndicator()))
        else if (_error != null)
          Padding(padding: const EdgeInsets.all(30), child: Center(child: Text(_error!, style: const TextStyle(color: AppTheme.danger))))
        else if (list.isEmpty)
          const Padding(
              padding: EdgeInsets.all(40),
              child: Center(child: Text('No routes or deliveries in this period.', style: TextStyle(color: AppTheme.textSecondary))))
        else ...[
          TimDayList(days: list, s: s, orgName: ref.read(currentUserProvider)?.orgName),
          const SizedBox(height: 8),
          const Text('Worked out from route / delivery start and end and the time each stop was marked. '
              'Time spent inside each shop is not measured.',
              style: TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
        ],
      ]),
      ),
    );
  }

  Widget _kpi(String v, String l, {bool bad = false, bool warn = false}) => Container(
        width: context.isMobile ? (MediaQuery.of(context).size.width - 36) / 2 : 170,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AppTheme.border)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(v, style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800,
              color: bad ? AppTheme.danger : warn ? Colors.amber.shade800 : null)),
          Text(l, style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
        ]),
      );
}
