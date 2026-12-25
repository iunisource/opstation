import 'dart:async';

import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// "Save ledgers offline": walks the parties one by one through the ledger screen's OWN loader, so the
/// saved copies are exactly what that screen asks for. Active = had an invoice in the last 90 days.
class LedgerOfflineSave {
  /// Party ids with an invoice in [table] since 90 days ago (by [idColumn]).
  static Future<Set<String>> activeIds(String orgId, String table, String idColumn) async {
    final since = DateTime.now().subtract(const Duration(days: 90)).toUtc().toIso8601String();
    final out = <String>{};
    var from = 0;
    while (from < 50000) {
      final rows = await Supabase.instance.client
          .from(table)
          .select(idColumn)
          .eq('org_id', orgId)
          .gte('created_at', since)
          .order('created_at', ascending: false)
          .range(from, from + 999);
      final list = rows as List;
      for (final r in list) {
        final v = (r as Map)[idColumn];
        if (v is String && v.isNotEmpty) out.add(v);
      }
      if (list.length < 1000) break;
      from += 1000;
    }
    return out;
  }

  /// Asks which set to save, then loads each ledger with [loadOne] under a progress dialog.
  /// [afterwards] puts the screen back on whatever was open.
  static Future<void> run(
    BuildContext context, {
    required String noun, // 'customers' / 'suppliers'
    required List<String> allIds,
    required Future<Set<String>> Function() findActive,
    required Future<void> Function(String id) loadOne,
    required VoidCallback afterwards,
  }) async {
    Set<String> active;
    try {
      active = await findActive();
    } catch (_) {
      active = <String>{};
    }
    final activeList = [for (final id in allIds) if (active.contains(id)) id];
    if (!context.mounted) return;
    final choice = await showDialog<List<String>>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Save ledgers for offline use'),
        content: Text(
            'Opens each ledger once so it is saved on this computer and can be viewed without internet. '
            'Five run at a time. Keep this tab open while it runs.\n\n'
            'Active = had an invoice in the last 90 days.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Cancel')),
          OutlinedButton(
              onPressed: allIds.isEmpty ? null : () => Navigator.of(ctx).pop(allIds),
              child: Text('All $noun (${allIds.length})')),
          ElevatedButton(
              onPressed: activeList.isEmpty ? null : () => Navigator.of(ctx).pop(activeList),
              child: Text('Active $noun (${activeList.length})')),
        ],
      ),
    );
    if (choice == null || choice.isEmpty || !context.mounted) return;

    final progress = ValueNotifier<int>(0);
    var cancelled = false;
    unawaited(showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('Saving ledgers…'),
        content: ValueListenableBuilder<int>(
          valueListenable: progress,
          builder: (_, n, __) => Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            LinearProgressIndicator(value: n / choice.length),
            const SizedBox(height: 10),
            Text('$n of ${choice.length} saved'),
          ]),
        ),
        actions: [TextButton(onPressed: () => cancelled = true, child: const Text('Stop'))],
      ),
    ));
    // Several ledgers at a time (each already asks for its sections in parallel). A party that was
    // replaced by a newer one on screen still finishes asking, so its answers are saved all the same.
    var next = 0;
    Future<void> worker() async {
      while (!cancelled && context.mounted) {
        if (next >= choice.length) return;
        final id = choice[next++];
        try {
          await loadOne(id).timeout(const Duration(seconds: 40));
        } catch (_) {
          // slow or failed: skip this one and go on
        }
        progress.value++;
      }
    }

    await Future.wait([for (var i = 0; i < 5; i++) worker()]);
    if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
    afterwards();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(cancelled
              ? 'Stopped. ${progress.value} ledgers are saved.'
              : '${progress.value} ledgers saved for offline use.')));
    }
  }
}
