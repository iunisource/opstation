import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/format/money.dart';
import '../../../core/format/time_format.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';
import '../widgets/proof_viewer.dart';
import '../../../core/layout/narrow_layout.dart';
import 'collection_approval.dart';

/// One recorded payment waiting to be put on a Cash Receipt Voucher
/// (a row of the `pending_collections` view).
class PendingRow {
  final String sourceType, sourceId, customerId, customerName, receiptNo, manualRef;
  final String collectedById, collectedByName, mode, origin, proofPath, bankRef, approvalStatus, approvedBy, rejectReason;
  final double amount;
  final DateTime? at;
  PendingRow({
    required this.sourceType, required this.sourceId, required this.customerId, required this.customerName,
    required this.receiptNo, required this.manualRef, required this.collectedById, required this.collectedByName,
    required this.mode, required this.origin, required this.amount, required this.at, this.proofPath = '', this.bankRef = '', this.approvalStatus = 'pending', this.approvedBy = '', this.rejectReason = '',
  });
  String get key => '$sourceType:$sourceId';
  bool get isBank => mode == 'cheque' || mode == 'bank';

  factory PendingRow.fromMap(Map m) => PendingRow(
        sourceType: '${m['source_type'] ?? ''}',
        sourceId: '${m['source_id'] ?? ''}',
        customerId: '${m['customer_id'] ?? ''}',
        customerName: '${m['customer_name'] ?? ''}',
        receiptNo: '${m['receipt_no'] ?? ''}',
        manualRef: '${m['manual_ref'] ?? ''}',
        collectedById: '${m['collected_by_id'] ?? ''}',
        collectedByName: '${m['collected_by_name'] ?? ''}',
        mode: '${m['mode'] ?? 'cash'}',
        origin: '${m['origin'] ?? 'field'}',
        amount: (m['amount'] as num?)?.toDouble() ?? 0,
        at: DateTime.tryParse('${m['collected_at'] ?? ''}'),
        proofPath: '${m['proof_path'] ?? ''}',
        bankRef: '${m['bank_ref'] ?? ''}',
        approvalStatus: '${m['approval_status'] ?? 'pending'}',
        approvedBy: '${m['approved_by_name'] ?? ''}',
        rejectReason: '${m['reject_reason'] ?? ''}',
      );
}

class PendingPick {
  final List<PendingRow> rows;
  final String note; // difference between cash handed in and what was recorded ('' when none)
  PendingPick(this.rows, this.note);
}

/// "Pull from Pending" — every payment recorded by the field teams and the
/// office that is not yet on a CRV. Tick the ones received and add them as lines.
class PendingCollectionsSheet extends StatefulWidget {
  final String orgId;
  final Set<String> exclude; // keys already added to the voucher being edited
  final Map<String, String> customerLabel; // customer id -> label shown / used on the line
  final bool approvalOn; // collections need approval before they can go on a voucher
  final bool approveMode; // the approvers' view: approve / reject instead of adding lines
  final CollectionApprovalState approval;
  const PendingCollectionsSheet({
    super.key, required this.orgId, required this.exclude, required this.customerLabel,
    this.approvalOn = false, this.approveMode = false, this.approval = const CollectionApprovalState(),
  });

  /// Everything waiting in Pending (rejected ones are not counted), and how many of those can go on a voucher now.
  static Future<({int total, int ready})> counts(String orgId, {Set<String> exclude = const {}, bool approvalOn = false}) async {
    try {
      final r = await Supabase.instance.client.from('pending_collections').select('source_type, source_id, approval_status').eq('org_id', orgId);
      final rows = (r as List).where((m) => !exclude.contains('${m['source_type']}:${m['source_id']}') && !(approvalOn && '${m['approval_status']}' == 'rejected')).toList();
      final ready = rows.where((m) => !approvalOn || '${m['approval_status']}' == 'approved').length;
      return (total: rows.length, ready: ready);
    } catch (_) {
      return (total: 0, ready: 0);
    }
  }

  /// Collections still waiting for a decision.
  static Future<int> countAwaiting(String orgId) async {
    try {
      final r = await Supabase.instance.client.from('pending_collections').select('source_id').eq('org_id', orgId).eq('approval_status', 'pending');
      return (r as List).length;
    } catch (_) {
      return 0;
    }
  }

  static Future<PendingPick?> show(BuildContext context,
      {required String orgId, required Set<String> exclude, required Map<String, String> customerLabel, bool approvalOn = false}) =>
      _open(context, PendingCollectionsSheet(orgId: orgId, exclude: exclude, customerLabel: customerLabel, approvalOn: approvalOn));

  /// The approvers' list: approve or reject one or many.
  static Future<void> showApprovals(BuildContext context,
      {required String orgId, required Map<String, String> customerLabel, required CollectionApprovalState approval}) =>
      _open(context, PendingCollectionsSheet(orgId: orgId, exclude: const {}, customerLabel: customerLabel, approvalOn: true, approveMode: true, approval: approval));

  static Future<PendingPick?> _open(BuildContext context, PendingCollectionsSheet sheet) {
    final w = MediaQuery.of(context).size.width;
    return showGeneralDialog<PendingPick>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Pending collections',
      barrierColor: Colors.black38,
      transitionDuration: const Duration(milliseconds: 180),
      pageBuilder: (ctx, _, __) => Align(
        alignment: Alignment.centerRight,
        child: Material(
          elevation: 16,
          color: Colors.white,
          child: SizedBox(width: math.min(800, w), height: double.infinity, child: sheet),
        ),
      ),
      transitionBuilder: (ctx, anim, _, child) =>
          SlideTransition(position: Tween(begin: const Offset(1, 0), end: Offset.zero).animate(CurvedAnimation(parent: anim, curve: Curves.easeOut)), child: child),
    );
  }

  @override
  State<PendingCollectionsSheet> createState() => _PendingCollectionsSheetState();
}

class _PendingCollectionsSheetState extends State<PendingCollectionsSheet> {
  List<PendingRow> _rows = [];
  bool _loading = true;
  String? _error;
  String _filter = 'all'; // cash | bank | all
  String? _sp; // collected-by name
  bool _oldestFirst = true;
  final Set<String> _sel = {};
  final _handedCtrl = TextEditingController();
  String _q = ''; // search: collected-by, customer, amount, receipt no.
  String _status = 'pending'; // approvers' view: pending | approved | rejected
  bool _deciding = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _handedCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final r = await Supabase.instance.client.from('pending_collections').select().eq('org_id', widget.orgId).order('collected_at').limit(500);
      final rows = [for (final m in (r as List)) PendingRow.fromMap(m as Map)].where((x) => !widget.exclude.contains(x.key)).toList();
      if (mounted) setState(() { _rows = rows; _loading = false; });
    } catch (e) {
      if (mounted) setState(() { _error = friendlyError('Could not load pending collections', e); _loading = false; });
    }
  }

  String _cust(PendingRow r) {
    final l = widget.customerLabel[r.customerId];
    if (l != null && l.isNotEmpty) return l;
    return r.customerName.isNotEmpty ? r.customerName : r.customerId;
  }

  bool _matches(PendingRow r) {
    final q = _q.trim().toLowerCase();
    if (q.isEmpty) return true;
    final digits = q.replaceAll(',', '');
    return r.collectedByName.toLowerCase().contains(q) ||
        _cust(r).toLowerCase().contains(q) ||
        r.receiptNo.toLowerCase().contains(q) ||
        r.manualRef.toLowerCase().contains(q) ||
        r.amount.toStringAsFixed(2).contains(digits) ||
        r.amount.round().toString().contains(digits);
  }

  /// Can this row be ticked? Pull view: approved only (when approval is on). Approvers' view: not your own entry.
  bool _selectable(PendingRow r) {
    if (widget.approveMode) return !_isOwn(r);
    return !widget.approvalOn || r.approvalStatus == 'approved';
  }

  bool _isOwn(PendingRow r) => widget.approval.me.isNotEmpty && r.collectedById == widget.approval.me && !widget.approval.sole;

  List<PendingRow> get _shown {
    var l = _rows.where((r) {
      if (widget.approveMode) {
        if (r.approvalStatus != _status) return false;
      } else if (widget.approvalOn && r.approvalStatus == 'rejected') {
        return false;
      }
      if (_filter == 'cash' && r.isBank) return false;
      if (_filter == 'bank' && !r.isBank) return false;
      if (_sp != null && r.collectedByName != _sp) return false;
      return _matches(r);
    }).toList();
    l.sort((a, b) {
      final c = (a.at ?? DateTime(2000)).compareTo(b.at ?? DateTime(2000));
      return _oldestFirst ? c : -c;
    });
    return l;
  }

  Future<void> _cancelDecisions() async {
    final items = [for (final r in _rows) if (_sel.contains(r.key)) {'source_type': r.sourceType, 'source_id': r.sourceId}];
    if (items.isEmpty) return;
    setState(() => _deciding = true);
    try {
      final res = await cancelDecisions(widget.orgId, items);
      if (!mounted) return;
      final done = (res['done'] as num?)?.toInt() ?? 0, onV = (res['skipped_on_voucher'] as num?)?.toInt() ?? 0;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('$done moved back to awaiting${onV > 0 ? ' · $onV already on a voucher' : ''}'), behavior: SnackBarBehavior.floating));
      _sel.clear();
      await _load();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('Could not cancel', e))));
    }
    if (mounted) setState(() => _deciding = false);
  }

  Future<void> _decide(bool approve) async {
    final items = [for (final r in _rows) if (_sel.contains(r.key)) {'source_type': r.sourceType, 'source_id': r.sourceId}];
    if (items.isEmpty) return;
    String? reason;
    if (!approve) {
      final ctrl = TextEditingController();
      reason = await showDialog<String>(
        context: context,
        builder: (dctx) => AlertDialog(
          title: Text('Reject ${items.length} collection${items.length == 1 ? '' : 's'}', style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
          content: TextField(controller: ctrl, autofocus: true, maxLines: 2, decoration: const InputDecoration(labelText: 'Reason (required)')),
          actions: [
            TextButton(onPressed: () => Navigator.of(dctx).pop(), child: const Text('Cancel')),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
              onPressed: () => ctrl.text.trim().isEmpty ? null : Navigator.of(dctx).pop(ctrl.text.trim()),
              child: const Text('Reject'),
            ),
          ],
        ),
      );
      if (reason == null) return;
    }
    setState(() => _deciding = true);
    try {
      final res = await decideCollections(widget.orgId, items, approve, reason: reason);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(decisionSummary(res, approve)), behavior: SnackBarBehavior.floating));
      _sel.clear();
      await _load();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('Could not save the decision', e))));
    }
    if (mounted) setState(() => _deciding = false);
  }

  double get _selTotal => _rows.where((r) => _sel.contains(r.key)).fold(0.0, (s, r) => s + r.amount);

  Widget _pill(String label, bool on, VoidCallback tap) => Padding(
        padding: const EdgeInsets.only(right: 6),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: tap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
            decoration: BoxDecoration(
              color: on ? AppTheme.primary : Colors.white,
              border: Border.all(color: on ? AppTheme.primary : const Color(0xFFCBD5E1)),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Text(label, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: on ? Colors.white : const Color(0xFF475569))),
          ),
        ),
      );

  Future<void> _openProof(String path) => showProofViewer(context, path);

  Widget _tag(String t, Color bg, Color fg) => Container(
        margin: const EdgeInsets.only(left: 4),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(9)),
        child: Text(t, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: fg)),
      );

  Widget _age(DateTime? at) {
    if (at == null) return const SizedBox();
    final a = at.toLocal(), n = DateTime.now();
    final days = DateTime(n.year, n.month, n.day).difference(DateTime(a.year, a.month, a.day)).inDays;
    if (days <= 0) return _tag('today', const Color(0xFFDCFCE7), const Color(0xFF15803D));
    if (days < 3) return _tag('$days d', const Color(0xFFFFEDD5), const Color(0xFFC2410C));
    return _tag('$days d', const Color(0xFFFEE2E2), const Color(0xFFB91C1C));
  }

  /// One collection as a card on a phone.
  Widget _narrowRow(PendingRow r, bool can, bool on, String no) {
    void toggle() => setState(() { if (on) { _sel.remove(r.key); } else { _sel.add(r.key); } });
    return InkWell(
      onTap: !can ? null : toggle,
      child: Container(
        color: on ? const Color(0xFFEFF6FF) : (can ? null : const Color(0xFFF8FAFC)),
        decoration: on ? null : const BoxDecoration(border: Border(bottom: BorderSide(color: Color(0xFFF1F5F9)))),
        padding: const EdgeInsets.fromLTRB(6, 8, 12, 8),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(width: 34, child: Checkbox(value: on, onChanged: !can ? null : (_) => toggle())),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(child: Text(_cust(r), maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700))),
              const SizedBox(width: 8),
              Text(money(r.amount), style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: AppTheme.primary)),
            ]),
            const SizedBox(height: 3),
            Wrap(spacing: 8, runSpacing: 2, crossAxisAlignment: WrapCrossAlignment.center, children: [
              Text(no, style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: AppTheme.primary)),
              if (r.receiptNo.isNotEmpty && r.manualRef.isNotEmpty) Text('ref ${r.manualRef}', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
              if (r.isBank) Text(r.mode == 'cheque' ? 'Cheque' : 'Bank transfer', style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
              if (r.proofPath.isNotEmpty)
                InkWell(onTap: () => _openProof(r.proofPath), child: const Icon(Icons.attach_file, size: 15, color: AppTheme.primary)),
            ]),
            const SizedBox(height: 3),
            Wrap(spacing: 4, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
              Text('${r.collectedByName} · ${r.at == null ? '' : DateFormat(orgTime('dd MMM HH:mm')).format(r.at!.toLocal())}', style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
              r.origin == 'office' ? _tag('Office', const Color(0xFFFFEDD5), const Color(0xFFC2410C)) : _tag('Field', const Color(0xFFDBEAFE), const Color(0xFF1D4ED8)),
              _age(r.at),
              if (widget.approvalOn)
                if (r.approvalStatus == 'approved')
                  _tag('Approved${r.approvedBy.isEmpty ? '' : ' · ${r.approvedBy}'}', const Color(0xFFDCFCE7), const Color(0xFF15803D))
                else if (r.approvalStatus == 'rejected')
                  _tag('Rejected${r.rejectReason.isEmpty ? '' : ' · ${r.rejectReason}'}', const Color(0xFFFEE2E2), const Color(0xFFB91C1C))
                else
                  _tag('Awaiting approval', const Color(0xFFFEF3C7), const Color(0xFFB45309)),
              if (widget.approveMode && _isOwn(r)) _tag('Your entry', const Color(0xFFE2E8F0), const Color(0xFF475569)),
            ]),
          ])),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scope = _rows.where((r) => widget.approveMode ? r.approvalStatus == _status : !(widget.approvalOn && r.approvalStatus == 'rejected')).toList();
    final cash = scope.where((r) => !r.isBank).length, bank = scope.where((r) => r.isBank).length;
    final people = {for (final r in scope) if (r.collectedByName.isNotEmpty) r.collectedByName}.toList()..sort();
    final shown = _shown;
    final pickable = shown.where(_selectable).toList();
    final allShownSelected = pickable.isNotEmpty && pickable.every((r) => _sel.contains(r.key));
    int nStatus(String st) => _rows.where((r) => r.approvalStatus == st).length;
    final handed = double.tryParse(_handedCtrl.text.replaceAll(',', '').trim());
    final diff = handed == null ? null : handed - _selTotal;
    final narrow = isNarrowWidth(context);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(18, 14, 10, 10),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(widget.approveMode ? 'Collections for approval' : 'Pending collections', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
              const SizedBox(height: 3),
              Text(
                widget.approveMode
                    ? 'Tick one or many and approve or reject. Only approved collections can be added to a Cash Receipt Voucher.'
                    : widget.approvalOn
                        ? 'Recorded by field teams and office staff. Only approved collections can be added; the rest are waiting for an approver.'
                        : 'Recorded by field teams and office staff, not yet on a Cash Receipt Voucher. Tick the ones you have received and add them as lines.',
                style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary),
              ),
            ]),
          ),
          if (widget.approveMode && widget.approval.canManage)
            TextButton.icon(
              icon: const Icon(Icons.manage_accounts_outlined, size: 16),
              label: const Text('Approvers'),
              onPressed: () async {
                final ok = await CollectionApproversDialog.show(context, widget.orgId);
                if (ok == true && mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Approvers saved')));
              },
            ),
          IconButton(icon: const Icon(Icons.close, size: 20), onPressed: () => Navigator.of(context).pop()),
        ]),
      ),
      const Divider(height: 1),
      Padding(
        padding: const EdgeInsets.fromLTRB(18, 10, 18, 10),
        child: rowScrollOnNarrow(narrow, [
          if (widget.approveMode) ...[
            _pill('Awaiting · ${nStatus('pending')}', _status == 'pending', () => setState(() { _status = 'pending'; _sel.clear(); })),
            _pill('Approved · ${nStatus('approved')}', _status == 'approved', () => setState(() { _status = 'approved'; _sel.clear(); })),
            _pill('Rejected · ${nStatus('rejected')}', _status == 'rejected', () => setState(() { _status = 'rejected'; _sel.clear(); })),
            const SizedBox(width: 8),
            Container(width: 1, height: 18, color: const Color(0xFFCBD5E1)),
            const SizedBox(width: 8),
          ],
          _pill('Cash · $cash', _filter == 'cash', () => setState(() => _filter = 'cash')),
          _pill('Bank / Cheque · $bank', _filter == 'bank', () => setState(() => _filter = 'bank')),
          _pill('All · ${scope.length}', _filter == 'all', () => setState(() => _filter = 'all')),
          const Spacer(),
          if (people.length > 1)
            DropdownButton<String?>(
              value: _sp,
              underline: const SizedBox(),
              isDense: true,
              hint: const Text('Collected by: All', style: TextStyle(fontSize: 12)),
              items: [
                const DropdownMenuItem<String?>(value: null, child: Text('Collected by: All', style: TextStyle(fontSize: 12))),
                for (final p in people) DropdownMenuItem<String?>(value: p, child: Text(p, style: const TextStyle(fontSize: 12))),
              ],
              onChanged: (v) => setState(() => _sp = v),
            ),
          const SizedBox(width: 10),
          _pill(_oldestFirst ? 'Oldest first' : 'Newest first', false, () => setState(() => _oldestFirst = !_oldestFirst)),
        ]),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(18, 0, 18, 8),
        child: TextField(
          decoration: const InputDecoration(
            isDense: true, hintText: 'Search collected-by, customer, amount or receipt no.',
            prefixIcon: Icon(Icons.search, size: 18), contentPadding: EdgeInsets.symmetric(vertical: 9),
          ),
          onChanged: (v) => setState(() => _q = v),
        ),
      ),
      if (narrow) Container(
        color: const Color(0xFFF8FAFC),
        padding: const EdgeInsets.fromLTRB(6, 2, 12, 2),
        child: Row(children: [
          Checkbox(
            value: allShownSelected,
            onChanged: pickable.isEmpty ? null : (v) => setState(() {
                  if (v == true) { _sel.addAll(pickable.map((r) => r.key)); } else { _sel.removeAll(pickable.map((r) => r.key)); }
                }),
          ),
          const Text('Select all', style: TextStyle(fontSize: 12.5)),
          const Spacer(),
          Text('${shown.length} shown', style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
        ]),
      ) else Container(
        color: const Color(0xFFF8FAFC),
        padding: const EdgeInsets.fromLTRB(14, 6, 18, 6),
        child: Row(children: [
          SizedBox(
            width: 34,
            child: Checkbox(
              value: allShownSelected,
              onChanged: pickable.isEmpty ? null : (v) => setState(() {
                    if (v == true) { _sel.addAll(pickable.map((r) => r.key)); } else { _sel.removeAll(pickable.map((r) => r.key)); }
                  }),
            ),
          ),
          const SizedBox(width: 104, child: Text('Receipt No.', style: _hd)),
          const Expanded(flex: 3, child: Text('Customer', style: _hd)),
          const Expanded(flex: 2, child: Text('Collected by', style: _hd)),
          const SizedBox(width: 92, child: Text('When', style: _hd)),
          const SizedBox(width: 56, child: Text('Age', style: _hd)),
          const SizedBox(width: 86, child: Text('Amount', style: _hd, textAlign: TextAlign.right)),
        ]),
      ),
      Expanded(
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _error != null
                ? Center(child: Text(_error!, style: const TextStyle(color: Colors.red)))
                : shown.isEmpty
                    ? Center(child: Text(widget.approveMode ? 'Nothing here.' : (widget.approvalOn && _rows.isNotEmpty ? 'Nothing approved yet. Collections waiting for approval are not shown here.' : 'Nothing pending.'), style: TextStyle(color: AppTheme.textSecondary)))
                    : ListView.builder(
                        itemCount: shown.length,
                        itemBuilder: (_, i) {
                          final r = shown[i];
                          final can = _selectable(r);
                          final on = can && _sel.contains(r.key);
                          final no = r.receiptNo.isNotEmpty ? r.receiptNo : (r.manualRef.isNotEmpty ? r.manualRef : '—');
                          if (narrow) return _narrowRow(r, can, on, no);
                          return InkWell(
                            onTap: !can ? null : () => setState(() { if (on) { _sel.remove(r.key); } else { _sel.add(r.key); } }),
                            child: Container(
                              color: on ? const Color(0xFFEFF6FF) : (can ? null : const Color(0xFFF8FAFC)),
                              decoration: on ? null : const BoxDecoration(border: Border(bottom: BorderSide(color: Color(0xFFF1F5F9)))),
                              padding: const EdgeInsets.fromLTRB(14, 4, 18, 4),
                              child: Row(children: [
                                SizedBox(width: 34, child: Checkbox(value: on, onChanged: !can ? null : (v) => setState(() { if (v == true) { _sel.add(r.key); } else { _sel.remove(r.key); } }))),
                                SizedBox(
                                  width: 104,
                                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                    Text(no, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppTheme.primary)),
                                    if (r.receiptNo.isNotEmpty && r.manualRef.isNotEmpty)
                                      Text('ref ${r.manualRef}', style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
                                  ]),
                                ),
                                Expanded(
                                  flex: 3,
                                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                    Row(children: [
                                      Flexible(child: Text(_cust(r), maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12))),
                                      if (r.proofPath.isNotEmpty)
                                        InkWell(
                                          onTap: () => _openProof(r.proofPath),
                                          child: const Padding(padding: EdgeInsets.only(left: 4), child: Icon(Icons.attach_file, size: 14, color: AppTheme.primary)),
                                        ),
                                    ]),
                                    if (r.isBank) Text(r.mode == 'cheque' ? 'Cheque' : 'Bank transfer', style: const TextStyle(fontSize: 10, color: AppTheme.textSecondary)),
                                    if (widget.approvalOn)
                                      Row(children: [
                                        if (r.approvalStatus == 'approved')
                                          _tag('Approved${r.approvedBy.isEmpty ? '' : ' · ${r.approvedBy}'}', const Color(0xFFDCFCE7), const Color(0xFF15803D))
                                        else if (r.approvalStatus == 'rejected')
                                          Flexible(child: _tag('Rejected${r.rejectReason.isEmpty ? '' : ' · ${r.rejectReason}'}', const Color(0xFFFEE2E2), const Color(0xFFB91C1C)))
                                        else
                                          _tag('Awaiting approval', const Color(0xFFFEF3C7), const Color(0xFFB45309)),
                                        if (widget.approveMode && _isOwn(r)) _tag('Your entry', const Color(0xFFE2E8F0), const Color(0xFF475569)),
                                      ]),
                                  ]),
                                ),
                                Expanded(
                                  flex: 2,
                                  child: Row(children: [
                                    Flexible(child: Text(r.collectedByName, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12))),
                                    r.origin == 'office'
                                        ? _tag('Office', const Color(0xFFFFEDD5), const Color(0xFFC2410C))
                                        : _tag('Field', const Color(0xFFDBEAFE), const Color(0xFF1D4ED8)),
                                  ]),
                                ),
                                SizedBox(width: 92, child: Text(r.at == null ? '' : DateFormat(orgTime('dd MMM HH:mm')).format(r.at!.toLocal()), style: const TextStyle(fontSize: 11.5))),
                                SizedBox(width: 56, child: Align(alignment: Alignment.centerLeft, child: _age(r.at))),
                                SizedBox(width: 86, child: Text(money(r.amount), textAlign: TextAlign.right, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700))),
                              ]),
                            ),
                          );
                        },
                      ),
      ),
      if (widget.approveMode)
        Container(
          padding: const EdgeInsets.fromLTRB(18, 12, 18, 12),
          decoration: const BoxDecoration(color: Color(0xFFF8FAFC), border: Border(top: BorderSide(color: Color(0xFFE2E8F0)))),
          child: rowOrWrap(narrow, [
            Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Selected', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
              Text('${_sel.length} receipt${_sel.length == 1 ? '' : 's'} · Rs. ${money(_selTotal)}', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
            ]),
            const Spacer(),
            OutlinedButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
            const SizedBox(width: 10),
            if (_status != 'rejected') ...[
              OutlinedButton(
                style: OutlinedButton.styleFrom(foregroundColor: Colors.red, side: const BorderSide(color: Colors.red)),
                onPressed: _sel.isEmpty || _deciding ? null : () => _decide(false),
                child: Text('Reject ${_sel.length}'),
              ),
              const SizedBox(width: 10),
            ],
            if (_status != 'pending') ...[
              OutlinedButton(
                style: OutlinedButton.styleFrom(foregroundColor: const Color(0xFFB45309), side: const BorderSide(color: Color(0xFFB45309))),
                onPressed: _sel.isEmpty || _deciding ? null : _cancelDecisions,
                child: Text(_status == 'approved' ? 'Cancel approval ${_sel.length}' : 'Re-open ${_sel.length}'),
              ),
              const SizedBox(width: 10),
            ],
            if (_status != 'approved')
              ElevatedButton(
                style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF15803D), padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12)),
                onPressed: _sel.isEmpty || _deciding ? null : () => _decide(true),
                child: _deciding
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                    : Text('Approve ${_sel.length}'),
              ),
          ]),
        )
      else
      Container(
        padding: const EdgeInsets.fromLTRB(18, 12, 18, 12),
        decoration: const BoxDecoration(color: Color(0xFFF8FAFC), border: Border(top: BorderSide(color: Color(0xFFE2E8F0)))),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          rowOrWrap(narrow, [
            Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Selected', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
              Text('${_sel.length} receipt${_sel.length == 1 ? '' : 's'} · Rs. ${money(_selTotal)}', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
            ]),
            const Spacer(),
            Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
              const Text('Cash handed in (optional)', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
              SizedBox(
                width: 130,
                child: TextField(
                  controller: _handedCtrl,
                  textAlign: TextAlign.right,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.,]'))],
                  decoration: const InputDecoration(isDense: true, hintText: '0.00', contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 7)),
                  onChanged: (_) => setState(() {}),
                ),
              ),
            ]),
            const SizedBox(width: 14),
            SizedBox(
              width: 110,
              child: diff == null
                  ? const SizedBox()
                  : diff.abs() < 0.005
                      ? const Text('✓ matches', style: TextStyle(color: Color(0xFF15803D), fontWeight: FontWeight.w700))
                      : Text(diff < 0 ? 'Short Rs. ${money(-diff)}' : 'Excess Rs. ${money(diff)}', style: const TextStyle(color: Color(0xFFB91C1C), fontWeight: FontWeight.w700, fontSize: 12.5)),
            ),
          ]),
          const SizedBox(height: 8),
          rowOrWrap(narrow, [
            if (!narrow) const Expanded(child: Text('A difference is noted on the voucher. It does not block adding the lines.', style: TextStyle(fontSize: 11, color: AppTheme.textSecondary))),
            OutlinedButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
            const SizedBox(width: 10),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12)),
              onPressed: _sel.isEmpty ? null : () {
                final picked = _rows.where((r) => _sel.contains(r.key)).toList()
                  ..sort((a, b) => (a.at ?? DateTime(2000)).compareTo(b.at ?? DateTime(2000)));
                var note = '';
                if (diff != null && diff.abs() >= 0.005) {
                  note = 'Cash handed in Rs. ${money(handed)} vs Rs. ${money(_selTotal)} recorded (${diff < 0 ? 'short' : 'excess'} Rs. ${money(diff.abs())}).';
                }
                Navigator.of(context).pop(PendingPick(picked, note));
              },
              child: Text('Add ${_sel.length} line${_sel.length == 1 ? '' : 's'} to voucher'),
            ),
          ]),
        ]),
      ),
    ]);
  }
}

const _hd = TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: AppTheme.textSecondary);

/// The description written on a CRV line for one collection, e.g.
/// "Receipt CR-AH-0043 · Ali H. · Ref B1250" (paperless) or "CR B1250 · Faisal" (manual).
String collectionLineDescription({String receiptNo = '', String manualRef = '', String collectedBy = '', String mode = 'cash', String bankRef = ''}) {
  final bank = mode == 'cash' ? '' : '${mode == 'cheque' ? 'Cheque' : 'Bank transfer'}${bankRef.isEmpty ? '' : ' $bankRef'}';
  final parts = <String>[
    if (receiptNo.isNotEmpty) 'Receipt $receiptNo' else if (manualRef.isNotEmpty) 'CR $manualRef',
    if (collectedBy.isNotEmpty) collectedBy,
    if (receiptNo.isNotEmpty && manualRef.isNotEmpty) 'Ref $manualRef',
    if (bank.isNotEmpty) bank,
  ];
  return parts.join(' · ');
}
