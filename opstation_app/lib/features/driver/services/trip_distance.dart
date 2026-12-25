import 'dart:math';

import '../../../core/database/app_database.dart';
import '../../../core/utils/delivery_locations.dart';
import '../../dispatch/models/delivery.dart';

/// The total distance of a trip, shown when the trip ends.
///
/// It is added up from the places already recorded on the job, in the same order the driver's
/// report uses: the start point, then every delivered stop's captured location (in stop order),
/// then the return point. Each leg is the straight line between two recorded points, so it needs no
/// signal and no tracking while driving, and it reads a little shorter than the odometer.
class TripDistance {
  TripDistance._();

  /// Kilometres for [d], or null when fewer than two points were recorded (shown as a dash).
  static Future<double?> totalKmOrNull(AppDatabase db, Delivery d) async {
    final locs = await DeliveryLocations.read(db, d.id);
    var n = (locs.start != null ? 1 : 0) + (locs.end != null ? 1 : 0);
    for (final s in d.stops) {
      if (s.status == DeliveryStopStatus.delivered &&
          s.capturedLat != null &&
          s.capturedLng != null) n++;
    }
    return n < 2 ? null : totalKm(db, d);
  }

  /// Kilometres for [d]; 0 when fewer than two points were recorded.
  static Future<double> totalKm(AppDatabase db, Delivery d) async {
    final locs = await DeliveryLocations.read(db, d.id);
    final stops = List<DeliveryStop>.from(d.stops)
      ..sort((a, b) => a.sequence.compareTo(b.sequence));
    final pts = <(double, double)>[
      if (locs.start != null) (locs.start!.lat, locs.start!.lng),
      for (final s in stops)
        if (s.status == DeliveryStopStatus.delivered &&
            s.capturedLat != null &&
            s.capturedLng != null)
          (s.capturedLat!, s.capturedLng!),
      if (locs.end != null) (locs.end!.lat, locs.end!.lng),
    ];
    var km = 0.0;
    for (var i = 0; i + 1 < pts.length; i++) {
      km += haversineKm(pts[i].$1, pts[i].$2, pts[i + 1].$1, pts[i + 1].$2);
    }
    return km;
  }

  static double haversineKm(
      double lat1, double lng1, double lat2, double lng2) {
    const earthKm = 6371.0;
    double rad(double d) => d * pi / 180.0;
    final dLat = rad(lat2 - lat1);
    final dLng = rad(lng2 - lng1);
    final a = sin(dLat / 2) * sin(dLat / 2) +
        cos(rad(lat1)) * cos(rad(lat2)) * sin(dLng / 2) * sin(dLng / 2);
    return earthKm * 2 * atan2(sqrt(a), sqrt(1 - a));
  }
}
