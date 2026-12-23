import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/utils/friendly_error.dart';
import '../../../core/format/time_format.dart';

/// Fix one collection (admins / master admins): correct the slip number and/or
/// the amount (amount only before the collection is on a receipt voucher, SQL 545),
/// mark it "not a real slip" when the real number is unknown, or — when the slip
/// belongs to an issued book — release the slip for re-use (SQL 482; the old entry
/// is NOT changed). [serial] = the slip to release (default: the first number on
/// the entry). Returns true when something changed.
Future<bool> receiptFixDialog(BuildContext context, Map<String, dynamic> visit, {int? serial}) async {
  final db = Supabase.instance.client;
  final numCtl = TextEditingController();
  final amtCtl = TextEditingController(text: '${(visit['amount'] is num) ? _plainNum(visit['amount'] as num) : ''}');
  final otherCtl = TextEditingController();
  const reasons = ['Typo', 'Slip from another book', 'Test entry', 'Other'];
  String? reason;
  var mode = 'fix'; // fix | unknown | release
  var checked = false;
  var onVoucher = false;
  var inBook = false;
  final slip = serial ??
      int.tryParse(RegExp(r'\d+').firstMatch('${visit['receipt_number'] ?? ''}')?.group(0) ?? '');
  String? err;
  var busy = false;
  final at = DateTime.tryParse('${visit['timestamp'] ?? visit['at'] ?? ''}')?.toLocal();
  final shop = '${(visit['customers'] is Map ? (visit['customers'] as Map)['shop_name'] : visit['shop']) ?? ''}';
  var orgId = '${visit['org_id'] ?? ''}';
  final oldAmount = (visit['amount'] as num?)?.toDouble();

  // Is it on a voucher (amount locked)? Does the slip belong to an issued book (release possible)?
  try {
    final l = await db.from('crv_voucher_lines').select('id').eq('source_type', 'visit').eq('source_id', '${visit['id']}').limit(1);
    onVoucher = (l as List).isNotEmpty;
  } catch (_) {}
  if (orgId.isEmpty) {
    try {
      final r = await db.from('visits').select('org_id').eq('id', '${visit['id']}').maybeSingle();
      orgId = '${r?['org_id'] ?? ''}';
    } catch (_) {}
  }
  if (slip != null && orgId.isNotEmpty) {
    try {
      final bk = await db.from('receipt_books').select('id').eq('org_id', orgId).lte('start_no', slip).gte('end_no', slip).limit(1);
      inBook = (bk as List).isNotEmpty;
    } catch (_) {}
  }
  if (!context.mounted) return false;

  final done = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(builder: (ctx, setD) {
      String reasonText() => reason == 'Other' ? otherCtl.text.trim() : (reason ?? '');

      Future<void> save() async {
        if (reason == null || reasonText().isEmpty) {
          setD(() => err = reason == 'Other' ? 'Type the reason.' : 'Choose why it is wrong.');
          return;
        }
        double? newAmt;
        if (mode == 'fix') {
          final amtText = amtCtl.text.replaceAll(',', '').trim();
          newAmt = amtText.isEmpty ? null : double.tryParse(amtText);
          if (amtText.isNotEmpty && (newAmt == null || newAmt <= 0)) {
            setD(() => err = 'Enter a valid amount.');
            return;
          }
          final amtChanged = !onVoucher && newAmt != null && newAmt != oldAmount;
          if (!amtChanged && !RegExp(r'\d').hasMatch(numCtl.text)) {
            setD(() => err = 'Enter the correct slip number or change the amount.');
            return;
          }
          if (!amtChanged) newAmt = null;
        }
        if (mode == 'release' && !checked) {
          setD(() => err = 'Check the physical slip book first, then tick the box.');
          return;
        }
        if (mode == 'release' && slip == null) {
          setD(() => err = 'This entry has no slip number to release.');
          return;
        }
        setD(() { busy = true; err = null; });
        try {
          if (mode == 'release') {
            await db.rpc('receipt_slip_release', params: {
              'p_visit': '${visit['id']}', 'p_serial': slip, 'p_reason': reasonText(), 'p_verified': checked,
            });
          } else if (mode == 'unknown') {
            await db.rpc('receipt_mark_unknown', params: {'p_visit': '${visit['id']}', 'p_reason': reasonText()});
          } else {
            await db.rpc('receipt_fix2', params: {
              'p_visit': '${visit['id']}',
              'p_new': numCtl.text.trim().isEmpty ? null : numCtl.text.trim(),
              'p_amount': newAmt,
              'p_reason': reasonText(),
            });
          }
          if (ctx.mounted) Navigator.pop(ctx, true);
        } catch (e) {
          setD(() { busy = false; err = friendlyError('Could not save', e); });
        }
      }

      final shown = [
        if ('${visit['user_name'] ?? ''}'.isNotEmpty) '${visit['user_name']}',
        if (at != null) DateFormat(orgTime('d MMM yyyy, h:mm a')).format(at),
        if (shop.isNotEmpty) shop,
      ].join(' · ');

      return AlertDialog(
        title: Text('Fix CR# ${visit['receipt_number'] ?? ''}'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(shown, style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
              const SizedBox(height: 14),
              if (mode == 'fix') ...[
                const Text('What is the real slip number?', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                const SizedBox(height: 6),
                TextField(
                  controller: numCtl,
                  autofocus: true,
                  decoration: const InputDecoration(hintText: 'e.g. A3177', isDense: true, border: OutlineInputBorder()),
                ),
                const SizedBox(height: 12),
                const Text('Amount (Rs)', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                const SizedBox(height: 6),
                TextField(
                  controller: amtCtl,
                  enabled: !onVoucher,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(isDense: true, border: OutlineInputBorder()),
                ),
                if (onVoucher)
                  const Padding(
                    padding: EdgeInsets.only(top: 4),
                    child: Text('On a receipt voucher: reverse the voucher first to change the amount.',
                        style: TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
                  )
                else
                  const Padding(
                    padding: EdgeInsets.only(top: 4),
                    child: Text('Change it only if it was typed wrong. An approved collection goes back to awaiting approval.',
                        style: TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
                  ),
                const SizedBox(height: 6),
                Wrap(spacing: 4, children: [
                  TextButton(
                    onPressed: () => setD(() { mode = 'unknown'; err = null; }),
                    child: const Text("I don't know the real number", style: TextStyle(fontSize: 12.5)),
                  ),
                  if (inBook && slip != null)
                    TextButton(
                      onPressed: () => setD(() { mode = 'release'; err = null; }),
                      child: Text('Release slip $slip for re-use', style: const TextStyle(fontSize: 12.5)),
                    ),
                ]),
              ] else ...[
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: const Color(0xFFFFF4DC), borderRadius: BorderRadius.circular(8)),
                  child: Text(
                    mode == 'unknown'
                        ? 'This marks the entry as not a real slip. Its amount and date stay.'
                        : 'The entry is NOT changed — it keeps its CR# and stays searchable. Slip $slip only becomes free again for the holder of its book.',
                    style: const TextStyle(fontSize: 12.5),
                  ),
                ),
                if (mode == 'release')
                  CheckboxListTile(
                    value: checked,
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    onChanged: (v) => setD(() => checked = v == true),
                    title: const Text('I have checked the physical slip book', style: TextStyle(fontSize: 13)),
                  ),
              ],
              const SizedBox(height: 12),
              const Text('Why is it wrong?', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
              const SizedBox(height: 6),
              Wrap(spacing: 6, runSpacing: 4, children: [
                for (final r in reasons)
                  ChoiceChip(
                    label: Text(r == 'Other' ? 'Other…' : r, style: const TextStyle(fontSize: 12.5)),
                    selected: reason == r,
                    onSelected: (_) => setD(() { reason = r; err = null; }),
                  ),
              ]),
              if (reason == 'Other') ...[
                const SizedBox(height: 8),
                TextField(
                  controller: otherCtl,
                  autofocus: true,
                  decoration: const InputDecoration(labelText: 'Reason', isDense: true, border: OutlineInputBorder()),
                ),
              ],
              if (err != null) ...[
                const SizedBox(height: 8),
                Text(err!, style: const TextStyle(color: AppTheme.danger, fontSize: 12.5)),
              ],
            ]),
          ),
        ),
        actions: [
          if (mode != 'fix')
            TextButton(onPressed: busy ? null : () => setD(() { mode = 'fix'; err = null; }), child: const Text('Back')),
          TextButton(onPressed: busy ? null : () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(
            onPressed: busy ? null : save,
            child: Text(mode == 'release' ? 'Release' : mode == 'unknown' ? 'Mark as not a real slip' : 'Save'),
          ),
        ],
      );
    }),
  );
  if (done == true && context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
        content: Text(mode == 'release'
            ? 'Slip $slip released for re-use — the old entry is unchanged'
            : mode == 'unknown' ? 'Marked as not a real slip' : 'Saved')));
  }
  return done == true;
}

String _plainNum(num n) => n == n.roundToDouble() ? n.round().toString() : n.toString();

/// All collections carrying slip [serial] (exact, or within a multi-slip
/// entry); pick one, then correct / release it.
Future<bool> receiptFixForSerial(BuildContext context, String orgId, int serial, {String letters = ''}) async {
  List<Map<String, dynamic>> rows;
  try {
    rows = List<Map<String, dynamic>>.from(await Supabase.instance.client
        .from('visits')
        .select('id, org_id, user_name, receipt_number, amount, timestamp, customers(shop_name)')
        .eq('org_id', orgId)
        .gt('amount', 0)
        .ilike('receipt_number', '%$serial%')
        .order('timestamp')
        .limit(50));
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(friendlyError('Could not load', e))));
    }
    return false;
  }
  rows = rows.where((v) {
    final cr = '${v['receipt_number'] ?? ''}';
    if (!RegExp(r'\d+').allMatches(cr).any((m) => m.group(0) == '$serial')) return false;
    // A lettered book's slip (SQL 487): the CR# must carry the letter too.
    return letters.isEmpty || cr.toUpperCase().contains(letters.toUpperCase());
  }).toList();
  if (!context.mounted) return false;
  if (rows.isEmpty) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('No collection carries slip $letters$serial.')));
    return false;
  }
  if (rows.length == 1) return receiptFixDialog(context, rows.first, serial: serial);
  final pick = await showDialog<Map<String, dynamic>>(
    context: context,
    builder: (ctx) => SimpleDialog(
      title: Text('Slip $letters$serial is on ${rows.length} collections — which one?'),
      children: [
        for (final v in rows)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, v),
            child: Text(
              [
                '${v['user_name'] ?? ''}',
                if (DateTime.tryParse('${v['timestamp'] ?? ''}') != null)
                  DateFormat(orgTime('d MMM yyyy, h:mm a')).format(DateTime.parse('${v['timestamp']}').toLocal()),
                '${(v['customers'] as Map?)?['shop_name'] ?? ''}',
                'Rs ${NumberFormat('#,##0').format(v['amount'] ?? 0)}',
              ].where((x) => x.isNotEmpty).join(' · '),
            ),
          ),
      ],
    ),
  );
  if (pick == null || !context.mounted) return false;
  return receiptFixDialog(context, pick, serial: serial);
}

/// Releases (SQL 482) for an org: "visitId|serial" → {id, reason, by_name, at}.
Future<Map<String, Map<String, dynamic>>> loadSlipReleases(String orgId) async {
  try {
    final rows = await Supabase.instance.client.from('receipt_slip_releases')
        .select('id, visit_id, serial, reason, by_name, at').eq('org_id', orgId).limit(5000);
    return {for (final r in rows as List) '${r['visit_id']}|${r['serial']}': Map<String, dynamic>.from(r as Map)};
  } catch (_) {
    return {}; // SQL 482 not run yet
  }
}
