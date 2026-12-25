import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

@JS('opsCache.get')
external JSPromise<JSString?> _jsGet(JSString key);
@JS('opsCache.put')
external JSPromise<JSAny?> _jsPut(JSString key, JSString value, JSNumber maxEntries, JSString meta);
@JS('opsCache.stale')
external JSPromise<JSString?> _jsStale(JSNumber olderThanMs, JSNumber limit);
@JS('opsCache.clear')
external JSPromise<JSAny?> _jsClear();

/// Saved copies of what the database last answered, kept in this browser (IndexedDB), so a screen that was
/// opened before still opens with no internet, or on a very slow one, and fills in fresh data when the
/// network answers. Only READS are saved or ever replayed: a table read (GET) and a short list of reporting
/// calls. A write is never saved, queued or answered from here.
///
/// Every saved answer belongs to the signed-in user (a copy saved for one person is never shown to another),
/// and everything is wiped on sign-out.
class OfflineCache {
  static const maxBytes = 3 * 1024 * 1024; // one answer; bigger ones are not saved
  static const maxEntries = 1500;

  /// Set while the screen in front is showing a saved copy: when that copy was taken. Null = live data.
  static final ValueNotifier<DateTime?> showingSavedFrom = ValueNotifier<DateTime?>(null);

  static Future<Map<String, dynamic>?> get(String key) async {
    try {
      final v = await _jsGet(key.toJS).toDart;
      final text = v?.toDart;
      if (text != null) return Map<String, dynamic>.from(jsonDecode(text) as Map);
    } catch (_) {}
    return null;
  }

  static Future<void> put(String key, int status, String contentType, Uint8List body, http.BaseRequest req) async {
    if (body.length > maxBytes) return;
    try {
      final value = jsonEncode({
        'at': DateTime.now().millisecondsSinceEpoch,
        'status': status,
        'ct': contentType,
        'body': utf8.decode(body, allowMalformed: true),
      });
      final meta = jsonEncode({
        'at': DateTime.now().millisecondsSinceEpoch,
        'm': req.method,
        'u': req.url.path.substring(req.url.path.indexOf('/rest/v1/')) + (req.url.hasQuery ? '?${req.url.query}' : ''),
        if (req is http.Request && req.method == 'POST') 'b': req.body,
      });
      await _jsPut(key.toJS, value.toJS, maxEntries.toJS, meta.toJS).toDart;
    } catch (_) {}
  }

  /// Saved copies older than [age], oldest first, with what is needed to ask again.
  static Future<List<Map<String, dynamic>>> stale(Duration age, int limit) async {
    try {
      final t = (await _jsStale(age.inMilliseconds.toJS, limit.toJS).toDart)?.toDart;
      if (t == null) return const [];
      return [for (final r in jsonDecode(t) as List) Map<String, dynamic>.from(r as Map)];
    } catch (_) {
      return const [];
    }
  }

  static Future<void> clear() async {
    try {
      await _jsClear().toDart;
    } catch (_) {}
    showingSavedFrom.value = null;
  }

  // ---- which requests may be saved -------------------------------------------------

  /// Reporting calls that only read. Anything not listed is never saved or replayed.
  static const _readRpcs = {
    'rpc_account_ledger', 'rpc_balance_sheet', 'rpc_balance_sheet_detail', 'rpc_cash_book', 'rpc_collection_report',
    'rpc_customer_aging', 'rpc_customer_aging_detail', 'rpc_customer_balance_report', 'rpc_customer_target_achievement',
    'rpc_dashboard_summary', 'rpc_facility_dashboard', 'rpc_intelligence_competitor', 'rpc_intelligence_latest',
    'rpc_margin_report', 'rpc_org_super_summary', 'rpc_overheads_summary', 'rpc_party_last_payment',
    'rpc_party_net_balances', 'rpc_pending_purchase_return_qty', 'rpc_po_line_metrics', 'rpc_processor_open_items',
    'rpc_processor_overdue_count', 'rpc_profit_loss', 'rpc_profit_loss_detail', 'rpc_profit_loss_txns',
    'rpc_report_distinct', 'rpc_report_query', 'rpc_sale_vs_recovery', 'rpc_stock_aging', 'rpc_stock_balance',
    'rpc_stock_unit_costs', 'rpc_supplier_balance_report', 'rpc_trial_balance', 'rpc_trial_balance_detail',
    'user_devices', 'device_change_log', 'device_change_pending', 'my_org_memberships', 'current_org',
    'field_dashboard_day', 'get_voucher_master', 'item_lookup', 'jv_line_history', 'fn_purchase_report',
    'fn_demand_plan', 'fn_production_plan', 'org_profile_summary', 'count_home_summary', 'global_search',
  };

  /// A cache key for this request, or null when it must never be saved (writes, sign-in, files, live feeds).
  static String? keyFor(http.BaseRequest r) {
    if (r is! http.Request) return null;
    final p = r.url.path;
    final i = p.indexOf('/rest/v1/');
    if (i < 0) return null;
    final rest = p.substring(i + 9);
    final user = _userOf(r.headers['Authorization'] ?? r.headers['authorization']);
    if (user == null) return null;
    if (r.method == 'GET') {
      if ((r.headers['Accept'] ?? r.headers['accept'] ?? '').contains('text/csv')) return null;
      return 'g|$user|$rest?${r.url.query}';
    }
    if (r.method == 'POST' && rest.startsWith('rpc/')) {
      final name = rest.substring(4);
      if (!_readRpcs.contains(name)) return null;
      return 'p|$user|$name|${r.body}';
    }
    return null;
  }

  /// The user id inside the sign-in token (a signed-in person only; the public key has none).
  static String? _userOf(String? auth) {
    try {
      if (auth == null || !auth.startsWith('Bearer ')) return null;
      final parts = auth.substring(7).split('.');
      if (parts.length != 3) return null;
      final m = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts[1])))) as Map;
      final sub = m['sub'];
      final role = m['role'];
      return (sub is String && role == 'authenticated') ? sub : null;
    } catch (_) {
      return null;
    }
  }
}

/// A thin strip above the screen while it is showing a saved copy instead of live data.
class OfflineBanner extends StatelessWidget {
  const OfflineBanner({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<DateTime?>(
      valueListenable: OfflineCache.showingSavedFrom,
      builder: (_, at, __) {
        if (at == null) return const SizedBox.shrink();
        final d = at.toLocal();
        String two(int n) => n.toString().padLeft(2, '0');
        final h = d.hour % 12 == 0 ? 12 : d.hour % 12;
        final when = '${d.day}/${d.month} $h:${two(d.minute)} ${d.hour >= 12 ? 'PM' : 'AM'}';
        return Material(
          color: const Color(0xFFFEF3C7),
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Row(children: [
              const Icon(Icons.cloud_off, size: 16, color: Color(0xFF92400E)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                    'No internet, or too slow. Showing saved data from $when. Refresh when the connection is back. Changes cannot be saved until then.',
                    style: const TextStyle(fontSize: 12.5, color: Color(0xFF92400E), fontWeight: FontWeight.w600)),
              ),
            ]),
          ),
        );
      },
    );
  }
}
