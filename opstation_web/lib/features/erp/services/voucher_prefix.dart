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

  /// The number a screen should store after asking the server for the next one.
  /// [number] is what `next_voucher_number` returned (a plain counter such as 6).
  /// With no organisation code the value is handed back untouched, so numbering
  /// behaves exactly as before. With a code it becomes `TTC-SI-2027-0006`.
  static Future<Object?> apply(String? orgId, Object? number, {String? type, int? year}) async {
    final p = await of(orgId);
    if (p.isEmpty || number == null) return number;
    final s = '$number';
    if (s.startsWith(p)) return s;
    if (type != null && RegExp(r'^\d+$').hasMatch(s)) {
      return '$p$type-${year ?? DateTime.now().year}-${s.padLeft(4, '0')}';
    }
    return '$p$s';
  }

  static void forget(String orgId) => _cache.remove(orgId);
}
