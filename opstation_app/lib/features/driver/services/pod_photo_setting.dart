import '../../../core/database/app_database.dart';
import 'driver_flags.dart';

/// "Proof of delivery photo is optional" (company switch org.pod_photo_optional).
/// Off or never set: the photo is compulsory when a stop is marked delivered / picked up.
/// The value is saved on the phone (see [DriverFlags]), so it also works without signal.
class PodPhotoSetting {
  /// True when the photo may be skipped. Saved value only (instant).
  static Future<bool> optional(AppDatabase db, String? orgId) =>
      DriverFlags.saved(db, orgId, DriverFlags.podKey);

  /// Reads the switches from the server and returns this one. Null when there is no signal.
  static Future<bool?> fetch(AppDatabase db, String? orgId) async {
    if (!await DriverFlags.refresh(db, orgId)) return null;
    return optional(db, orgId);
  }
}
