import 'package:supabase_flutter/supabase_flutter.dart';

/// Per-organisation voucher code (TTC, UTC …). With a code set a number reads
/// `TTC-SI-2027-0006`; an organisation without one keeps `SI-2027-0006`.
class VoucherPrefix {
  static final Map<String, (String, DateTime)> _cache = {};

  /// `'TTC-'`, or `''` when the organisation has no code.
  static Future<String> of(String? orgId) async {
    if (orgId == null || orgId.isEmpty) return '';
    final hit = _cache[orgId];
    if (hit != null && DateTime.now().difference(hit.$2).inMinutes < 5) return hit.$1;
    try {
      final r = await Supabase.instance.client.from('orgs').select('voucher_prefix').eq('id', orgId).maybeSingle();
      final code = '${r?['voucher_prefix'] ?? ''}'.trim();
      final p = code.isEmpty ? '' : '$code-';
      _cache[orgId] = (p, DateTime.now());
      return p;
    } catch (_) {
      return hit?.$1 ?? '';
    }
  }

  /// Puts the code in front of a finished number such as `SI-2027-0006`.
  static Future<String> apply(String? orgId, Object? number) async {
    final n = '$number';
    final p = await of(orgId);
    return (p.isEmpty || n.startsWith(p)) ? n : '$p$n';
  }

  static void forget(String orgId) => _cache.remove(orgId);
}
