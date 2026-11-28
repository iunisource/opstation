import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/format/time_format.dart';
import '../../../core/storage/photo_url.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/maps_link.dart';

/// Delivery information for a Delivery Order (delivery flow ON): every stop a
/// driver ran against the DO, newest first, with driver, time, cash, location
/// check, clickable GPS and proof photos.
class DoDelivery {
  /// Stops linked to a DO. Matches by `do_id`; for old stops that carry only
  /// the DO number it falls back to `so_invoice_number` — but only when that
  /// number is unique among this org's DOs (numbers can repeat), and only for
  /// stops that have no `do_id` of their own.
  static Future<List<Map<String, dynamic>>> load({
    required SupabaseClient client,
    required String orgId,
    required String doId,
    String? voucher,
  }) async {
    const cols = '*, deliveries!inner(id, driver_name, status, org_id, created_at)';
    var rows = <Map<String, dynamic>>[];
    final byId = await client
        .from('delivery_stops')
        .select(cols)
        .eq('do_id', doId)
        .eq('deliveries.org_id', orgId);
    rows = List<Map<String, dynamic>>.from(byId as List);

    final v = (voucher ?? '').trim();
    if (rows.isEmpty && v.isNotEmpty) {
      final same = await client
          .from('delivery_orders')
          .select('id')
          .eq('org_id', orgId)
          .eq('voucher_number', v);
      if ((same as List).length == 1) {
        final byNo = await client
            .from('delivery_stops')
            .select(cols)
            .eq('so_invoice_number', v)
            .isFilter('do_id', null)
            .eq('deliveries.org_id', orgId);
        rows = List<Map<String, dynamic>>.from(byNo as List);
      }
    }

    rows.removeWhere((r) => (r['deliveries'] as Map?)?['status'] == 'cancelled');
    DateTime key(Map<String, dynamic> r) =>
        DateTime.tryParse('${r['delivered_at'] ?? ''}') ??
        DateTime.tryParse('${(r['deliveries'] as Map?)?['created_at'] ?? ''}') ??
        DateTime.fromMillisecondsSinceEpoch(0);
    rows.sort((a, b) => key(b).compareTo(key(a)));
    return rows;
  }

  /// The attempt that completed the DO, if any (newest delivered stop).
  static Map<String, dynamic>? delivered(List<Map<String, dynamic>> a) {
    for (final s in a) {
      if (s['status'] == 'delivered') return s;
    }
    return null;
  }

  static String when(Object? iso) {
    final d = DateTime.tryParse('${iso ?? ''}');
    if (d == null) return '-';
    return DateFormat(orgTime('d MMM yyyy, h:mm a')).format(d.toLocal());
  }

  static String coords(num lat, num lng) =>
      '${lat.toStringAsFixed(5)}, ${lng.toStringAsFixed(5)}';

  static List<String> photoPaths(Map<String, dynamic> stop) {
    final raw = stop['photo_paths_json'] as String?;
    if (raw == null || raw.isEmpty || raw == '[]') return const [];
    try {
      final d = jsonDecode(raw);
      if (d is! List) return const [];
      return d.whereType<String>().where(PhotoUrl.isRemote).toList();
    } catch (_) {
      return const [];
    }
  }

  /// Summary lines for the DO voucher header — only when a stop delivered it.
  static Map<String, String> pdfRefs(List<Map<String, dynamic>> attempts) {
    final s = delivered(attempts);
    if (s == null) return const {};
    final driver = (s['deliveries'] as Map?)?['driver_name'] as String?;
    return {
      'Delivered': when(s['delivered_at']),
      if (driver != null && driver.trim().isNotEmpty) 'Delivered by': driver.trim(),
    };
  }

  /// The whole delivery history for the voucher: every attempt, newest first,
  /// with the same facts as the on-screen card (plain data for VoucherPdf).
  static List<Map<String, dynamic>> pdfAttempts(List<Map<String, dynamic>> attempts, {num? collectAmount}) {
    String pay(String? p) => p == 'cash' ? 'Cash' : (p == 'credit' ? 'Credit' : (p == 'not_required' ? 'Not required' : (p ?? '-')));
    String ver(Map<String, dynamic> s) {
      final v = s['verification'] as String? ?? 'pending';
      final d = s['distance_meters'];
      switch (v) {
        case 'verified':
          return d != null ? 'Verified (${d}m)' : 'Verified';
        case 'outside':
          return d != null ? 'Outside (${d}m)' : 'Outside';
        case 'no_location':
          return 'No GPS';
        default:
          return 'Pending';
      }
    }

    final out = <Map<String, dynamic>>[];
    for (var i = 0; i < attempts.length; i++) {
      final s = attempts[i];
      final status = s['status'] as String? ?? 'pending';
      final delivered = status == 'delivered';
      final failed = status == 'failed';
      final driver = ((s['deliveries'] as Map?)?['driver_name'] as String?)?.trim();
      final amount = s['amount'];
      final cash = s['cash_received'];
      final links = <List<String>>[];
      final cl = s['captured_lat'], cg = s['captured_lng'];
      if (cl is num && cg is num) {
        links.add([delivered ? 'GPS where delivered' : 'GPS at the stop', coords(cl, cg), mapsUrl(cl.toDouble(), cg.toDouble())]);
      }
      final tl = s['target_lat'], tg = s['target_lng'];
      if (tl is num && tg is num) {
        links.add(['Customer location', coords(tl, tg), mapsUrl(tl.toDouble(), tg.toDouble())]);
      }
      out.add({
        'title': 'Attempt ${attempts.length - i} · ${delivered ? 'Delivered' : (failed ? 'Failed' : 'Pending')}',
        'when': s['delivered_at'] != null ? when(s['delivered_at']) : '',
        'status': status,
        'fields': [
          ['Driver', (driver == null || driver.isEmpty) ? '-' : driver],
          if (delivered) ['Delivered at', when(s['delivered_at'])],
          ['Payment', pay(s['payment_type'] as String?)],
          if (collectAmount != null && i == 0) ['Collect (DO)', 'Rs ${collectAmount.toStringAsFixed(0)}']
          else if (amount is num && amount > 0) ['Amount', 'Rs ${amount.toStringAsFixed(0)}'],
          if (cash is num) ['Received', 'Rs ${cash.toStringAsFixed(0)}'],
          if (delivered || failed) ['Location check', ver(s)],
        ],
        'links': links,
        'reason': failed ? (s['failure_reason'] as String?)?.trim() : null,
        'note': (s['driver_note'] as String?)?.trim(),
        'photos': [for (final p in photoPaths(s).take(6)) PhotoUrl.build(p)],
      });
    }
    return out;
  }
}

class DoDeliveryCard extends StatelessWidget {
  const DoDeliveryCard({super.key, required this.attempts, this.onOpenDelivery, this.collectAmount});

  final List<Map<String, dynamic>> attempts;
  final void Function(String deliveryId)? onOpenDelivery;
  final num? collectAmount;

  static Widget _kv(String label, Widget value) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label.toUpperCase(),
              style: const TextStyle(
                  fontSize: 9, fontWeight: FontWeight.w700, letterSpacing: 0.8, color: AppTheme.textSecondary)),
          const SizedBox(height: 2),
          value,
        ],
      );

  static Widget _t(String v) =>
      Text(v, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600));

  static String _pay(String? p) {
    switch (p) {
      case 'cash':
        return 'Cash';
      case 'credit':
        return 'Credit';
      case 'not_required':
        return 'Not required';
      default:
        return p ?? '-';
    }
  }

  static String _ver(Map<String, dynamic> s) {
    final v = s['verification'] as String? ?? 'pending';
    final d = s['distance_meters'];
    switch (v) {
      case 'verified':
        return d != null ? 'Verified (${d}m)' : 'Verified';
      case 'outside':
        return d != null ? 'Outside (${d}m)' : 'Outside';
      case 'no_location':
        return 'No GPS';
      default:
        return 'Pending';
    }
  }

  static Widget _coord(Object? lat, Object? lng) => (lat is num && lng is num)
      ? Row(mainAxisSize: MainAxisSize.min, children: [
          CoordinatesLink(lat: lat.toDouble(), lng: lng.toDouble()),
          const SizedBox(width: 4),
          const Icon(Icons.open_in_new, size: 12, color: AppTheme.primary),
        ])
      : _t('-');

  @override
  Widget build(BuildContext context) {
    final latest = attempts.isEmpty ? null : attempts.first;
    final done = DoDelivery.delivered(attempts) != null;
    String chipText;
    Color chipColor;
    if (done) {
      chipText = 'Delivered';
      chipColor = AppTheme.success;
    } else if (latest != null && latest['status'] == 'failed') {
      chipText = 'Failed';
      chipColor = AppTheme.danger;
    } else if (latest != null) {
      final ds = (latest['deliveries'] as Map?)?['status'] as String?;
      chipText = ds == 'in_progress' ? 'On the way' : 'Assigned';
      chipColor = Colors.orange;
    } else {
      chipText = 'Not dispatched';
      chipColor = AppTheme.textSecondary;
    }

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFE5E7EB)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 10, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
          const Icon(Icons.local_shipping_outlined, size: 18, color: AppTheme.primary),
          const Text('Delivery', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14)),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
            decoration: BoxDecoration(color: chipColor.withOpacity(0.12), borderRadius: BorderRadius.circular(12)),
            child: Text(chipText, style: TextStyle(color: chipColor, fontSize: 11, fontWeight: FontWeight.w700)),
          ),
          if (attempts.length > 1)
            Text('${attempts.length} attempts · latest first',
                style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
        ]),
        if (attempts.isEmpty)
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text('No delivery recorded yet for this DO.',
                style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
          ),
        for (var i = 0; i < attempts.length; i++) _attempt(context, attempts[i], i + 1 == 1, attempts.length - i),
      ]),
    );
  }

  Widget _attempt(BuildContext context, Map<String, dynamic> s, bool first, int number) {
    final status = s['status'] as String? ?? 'pending';
    final failed = status == 'failed';
    final delivered = status == 'delivered';
    final del = s['deliveries'] as Map?;
    final driver = (del?['driver_name'] as String?)?.trim();
    final deliveryId = del?['id'] as String?;
    final cash = s['cash_received'];
    final amount = s['amount'];
    final note = (s['driver_note'] as String?)?.trim();
    final reason = (s['failure_reason'] as String?)?.trim();
    final photos = DoDelivery.photoPaths(s);
    final label = delivered ? 'Delivered' : (failed ? 'Failed' : (status == 'pending' ? 'Pending' : status));

    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.only(left: 12),
      decoration: BoxDecoration(
        border: Border(left: BorderSide(color: delivered ? AppTheme.success : (failed ? AppTheme.danger : const Color(0xFFE5E7EB)), width: 3)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(spacing: 10, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
          Text('Attempt $number · $label', style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12.5)),
          if (s['delivered_at'] != null)
            Text(DoDelivery.when(s['delivered_at']), style: const TextStyle(fontSize: 11, color: AppTheme.textSecondary)),
          if (deliveryId != null && onOpenDelivery != null)
            InkWell(
              onTap: () => onOpenDelivery!(deliveryId),
              child: const Text('Open delivery',
                  style: TextStyle(fontSize: 11, color: AppTheme.primary, decoration: TextDecoration.underline)),
            ),
        ]),
        const SizedBox(height: 8),
        Wrap(spacing: 26, runSpacing: 10, children: [
          _kv('Driver', _t(driver == null || driver.isEmpty ? '-' : driver)),
          if (delivered) _kv('Delivered at', _t(DoDelivery.when(s['delivered_at']))),
          _kv('Payment', _t(_pay(s['payment_type'] as String?))),
          if (collectAmount != null && first) _kv('Collect (DO)', _t('Rs ${collectAmount!.toStringAsFixed(0)}'))
          else if (amount is num && amount > 0) _kv('Amount', _t('Rs ${amount.toStringAsFixed(0)}')),
          if (cash is num) _kv('Received', _t('Rs ${cash.toStringAsFixed(0)}')),
          if (delivered || failed) _kv('Location check', _t(_ver(s))),
        ]),
        if (s['captured_lat'] != null || s['target_lat'] != null) ...[
          const SizedBox(height: 10),
          Wrap(spacing: 26, runSpacing: 10, children: [
            if (s['captured_lat'] != null)
              _kv(delivered ? 'GPS where delivered' : 'GPS at the stop', _coord(s['captured_lat'], s['captured_lng'])),
            if (s['target_lat'] != null) _kv('Customer location', _coord(s['target_lat'], s['target_lng'])),
          ]),
        ],
        if (failed && reason != null && reason.isNotEmpty) ...[
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(color: AppTheme.danger.withOpacity(0.08), borderRadius: BorderRadius.circular(6)),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.error_outline, size: 14, color: AppTheme.danger),
              const SizedBox(width: 6),
              Flexible(child: Text(reason, style: const TextStyle(fontSize: 12, color: AppTheme.danger))),
            ]),
          ),
        ],
        if (photos.isNotEmpty) ...[
          const SizedBox(height: 10),
          _kv(
            'Photos (tap to enlarge)',
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Wrap(spacing: 6, runSpacing: 6, children: [
                for (var p = 0; p < photos.length; p++)
                  InkWell(
                    onTap: () => _openPhotos(context, photos, p),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Image.network(PhotoUrl.build(photos[p]),
                          width: 72, height: 72, fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => Container(
                                width: 72,
                                height: 72,
                                color: AppTheme.background,
                                alignment: Alignment.center,
                                child: const Icon(Icons.broken_image_outlined, size: 20, color: AppTheme.textSecondary),
                              )),
                    ),
                  ),
              ]),
            ),
          ),
        ],
        if (note != null && note.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text('Note: $note', style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
        ],
      ]),
    );
  }

  static void _openPhotos(BuildContext context, List<String> paths, int start) {
    final ctrl = PageController(initialPage: start);
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.black,
        insetPadding: const EdgeInsets.all(16),
        child: SizedBox(
          width: 900,
          height: 640,
          child: Stack(children: [
            PageView.builder(
              controller: ctrl,
              itemCount: paths.length,
              itemBuilder: (_, i) => InteractiveViewer(
                child: Center(
                  child: Image.network(PhotoUrl.build(paths[i]), fit: BoxFit.contain,
                      errorBuilder: (_, __, ___) =>
                          const Icon(Icons.broken_image_outlined, color: Colors.white54, size: 48)),
                ),
              ),
            ),
            Positioned(
              top: 6,
              right: 6,
              child: IconButton(icon: const Icon(Icons.close, color: Colors.white), onPressed: () => Navigator.of(ctx).pop()),
            ),
          ]),
        ),
      ),
    );
  }
}
