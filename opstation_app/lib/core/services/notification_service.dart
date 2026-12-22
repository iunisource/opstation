import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:drift/drift.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import '../database/app_database.dart';
import '../database/app_database_provider.dart';
import '../supabase/supabase_pull_service.dart';
import '../audio/alarm_sound.dart';
import '../../features/auth/providers/auth_controller.dart';

/// Handles FCM token registration and notification permissions.
class NotificationService {
  // Foreground notification plumbing. firebase_messaging delivers
  // RemoteMessages while the app is open but does NOT display anything
  // automatically — that's the OS's job, and the OS only does it when
  // the app is in the background. We use flutter_local_notifications
  // to surface a banner ourselves on foreground delivery.
  static final FlutterLocalNotificationsPlugin _local =
      FlutterLocalNotificationsPlugin();
  static const AndroidNotificationChannel _channel =
      AndroidNotificationChannel(
    'opstation_alerts',
    'Opstation alerts',
    description: 'Order, delivery, and route alerts',
    importance: Importance.high,
  );
  static bool _localInitialized = false;
  // FCM listeners are process-wide; guard so repeated initialize() calls
  // (login, then session restore) never double-subscribe.
  static bool _fcmListening = false;

  final FirebaseMessaging _messaging = FirebaseMessaging.instance;
  final SupabaseClient _supabase;
  final AppDatabase _db;
  final Ref _ref;

  NotificationService(this._supabase, this._db, this._ref);

  /// Call after login AND after a remembered-session restore — registers the
  /// FCM listeners, requests permission and saves the FCM token.
  ///
  /// The listeners are attached FIRST and unconditionally: previously they
  /// were only reached after permission + token + a Supabase write, so any
  /// early return or thrown error (offline, permission denied) meant the app
  /// silently never heard a foreground push at all.
  Future<void> initialize(String userId) async {
    _attachFcmListeners();
    try {
      // Initialize the local notifications plugin once (and register the
      // Android channel) before the FCM listener starts firing.
      if (!_localInitialized) {
        await _local.initialize(
          const InitializationSettings(
            android: AndroidInitializationSettings('@mipmap/ic_launcher'),
          ),
        );
        // Channel is registered implicitly by Android on the first
        // show() call with matching AndroidNotificationDetails — explicit
        // registration tripped a Dart generic-parsing edge case and is
        // not actually required.
        _localInitialized = true;
      }

      // Request permission
      final settings = await _messaging.requestPermission(
        alert: true,
        badge: true,
        sound: true,
      );

      if (settings.authorizationStatus == AuthorizationStatus.denied) return;

      // Get token
      final token = await _messaging.getToken();
      if (token == null) return;

      // Save to local DB
      await (_db.update(_db.users)..where((u) => u.id.equals(userId)))
          .write(UsersCompanion(fcmToken: Value(token)));

      // Save to Supabase
      await _supabase
          .from('users')
          .update({'fcm_token': token})
          .eq('id', userId);

      // Listen for token refresh
      _messaging.onTokenRefresh.listen((newToken) async {
        await (_db.update(_db.users)..where((u) => u.id.equals(userId)))
            .write(UsersCompanion(fcmToken: Value(newToken)));
        await _supabase
            .from('users')
            .update({'fcm_token': newToken})
            .eq('id', userId);
      });

    } catch (_) {}
  }

  void _attachFcmListeners() {
    if (_fcmListening) return;
    _fcmListening = true;
    // App in foreground: we get the message directly (no OS banner).
    FirebaseMessaging.onMessage.listen(_handleForegroundMessage);
    // App in background: the OS showed the banner; when the driver taps it
    // the job must already be local, so pull now.
    FirebaseMessaging.onMessageOpenedApp.listen(_handleOpenedFromNotification);
    // App was terminated and launched by tapping the banner.
    FirebaseMessaging.instance.getInitialMessage().then((m) {
      if (m != null) _handleOpenedFromNotification(m);
    });
  }

  /// Bumped when a stock-count assignment push arrives with the app open, so
  /// the Storekeeper's list reloads at once.
  static final ValueNotifier<int> countAssignedTick = ValueNotifier<int>(0);

  bool _isCountAlert(RemoteMessage m) {
    final u = '${m.data['url'] ?? m.data['link_url'] ?? ''}';
    return u.contains('stock-counts');
  }

  bool _isJobAlert(RemoteMessage m) {
    final t = m.data['type'];
    return t == 'delivery_assigned' || t == 'pickup_assigned';
  }

  /// Pull this org's data so a newly-assigned job lands in local Drift and
  /// the driver-home stream refreshes on its own. Fire-and-forget.
  void pullOrgNow() {
    final user = _ref.read(authControllerProvider).valueOrNull;
    final orgId = user?.organizationId;
    if (orgId == null || orgId.isEmpty) return;
    // The driver's own jobs first (a few rows: the new job shows at once), then the rest.
    if (user != null) {
      _ref.read(supabasePullServiceProvider).pullMyDeliveries(user.id).catchError((_) => <String>[]);
    }
    _ref.read(supabasePullServiceProvider).pullOrgData(orgId).catchError((_) {});
  }

  void _handleOpenedFromNotification(RemoteMessage message) {
    if (_isJobAlert(message)) pullOrgNow();
  }

  void _handleForegroundMessage(RemoteMessage message) {
    // Delivery assignment: sound the alarm and pull the new job into local
    // Drift so the driver-home stream refreshes automatically. Done before the
    // banner so the alert is immediate even if the pull is slow.
    if (_isJobAlert(message)) {
      AlarmSound.instance.play();
      // Fire-and-forget; the Drift .watch() in driver_home reacts when rows land.
      pullOrgNow();
    }
    // Stock count handed to a storekeeper: ring and refresh their list.
    if (_isCountAlert(message)) {
      AlarmSound.instance.playLong(seconds: 5);
      countAssignedTick.value++;
    }
    final notification = message.notification;
    if (notification == null) return;
    debugPrint(
        'FCM foreground: ${notification.title} — ${notification.body}');
    // Surface a real banner — FCM doesn't auto-display in foreground.
    // Use message.hashCode as the notification id so concurrent messages
    // stack rather than overwriting each other.
    _local.show(
      message.hashCode,
      notification.title,
      notification.body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          _channel.id,
          _channel.name,
          channelDescription: _channel.description,
          icon: '@mipmap/ic_launcher',
          importance: Importance.high,
          priority: Priority.high,
        ),
      ),
    );
  }

  /// Shows a device-generated notification — no FCM, no server round-trip.
  /// Used for on-device reminders such as the idle-route nudge, which must
  /// work even when the phone has no connectivity.
  Future<void> showLocalAlert({
    required int id,
    required String title,
    required String body,
  }) async {
    try {
      if (!_localInitialized) {
        await _local.initialize(
          const InitializationSettings(
            android: AndroidInitializationSettings('@mipmap/ic_launcher'),
          ),
        );
        _localInitialized = true;
      }
      await _local.show(
        id,
        title,
        body,
        NotificationDetails(
          android: AndroidNotificationDetails(
            _channel.id,
            _channel.name,
            channelDescription: _channel.description,
            icon: '@mipmap/ic_launcher',
            importance: Importance.high,
            priority: Priority.high,
            enableVibration: true,
          ),
        ),
      );
    } catch (_) {}
  }

  // ── Idle-route nudges, scheduled with the phone's own alarm clock ─────────
  // A timer inside the app stops the moment the app is minimised or closed, so
  // the reminders are handed to Android/iOS to fire on their own, whether or
  // not the app is running. They are re-planned (cancel + schedule) every time
  // the route's last activity changes, and cancelled when the route ends.
  static const int _idleBaseId = 90001;
  static const int _idleSlots = 8; // first nudge at +60 min, then every 30 min
  static bool _tzReady = false;

  static String _idleLabel(int minutes) {
    if (minutes < 120) return '$minutes minutes';
    final h = minutes ~/ 60, m = minutes % 60;
    return m == 0 ? '$h hours' : '$h hr $m min';
  }

  /// Plans the nudges for a route whose last activity (route start or last
  /// visit) was at [lastActivity]: 60 minutes after it, then every 30 minutes,
  /// up to the 23:00 route cut-off. Replaces any plan made earlier.
  Future<void> scheduleIdleNudges(DateTime lastActivity) async {
    try {
      if (!_localInitialized) {
        await _local.initialize(
          const InitializationSettings(
            android: AndroidInitializationSettings('@mipmap/ic_launcher'),
          ),
        );
        _localInitialized = true;
      }
      if (!_tzReady) {
        tzdata.initializeTimeZones();
        _tzReady = true;
      }
      await cancelIdleNudges();
      final now = DateTime.now();
      var cutoff = DateTime(lastActivity.year, lastActivity.month, lastActivity.day, 23);
      if (!cutoff.isAfter(lastActivity)) cutoff = cutoff.add(const Duration(days: 1));
      for (var k = 0; k < _idleSlots; k++) {
        final minutes = 60 + 30 * k;
        final at = lastActivity.add(Duration(minutes: minutes));
        if (!at.isAfter(now.add(const Duration(seconds: 5)))) continue; // already past
        if (!at.isBefore(cutoff)) break;
        await _local.zonedSchedule(
          _idleBaseId + k,
          'No visit marked in ${_idleLabel(minutes)}',
          "If you've finished your route, please close it. Thanks.",
          tz.TZDateTime.from(at, tz.UTC),
          NotificationDetails(
            android: AndroidNotificationDetails(
              _channel.id,
              _channel.name,
              channelDescription: _channel.description,
              icon: '@mipmap/ic_launcher',
              importance: Importance.high,
              priority: Priority.high,
              enableVibration: true,
            ),
          ),
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
          uiLocalNotificationDateInterpretation:
              UILocalNotificationDateInterpretation.absoluteTime,
        );
      }
    } catch (_) {}
  }

  /// Drops every planned idle nudge (route closed, signed out).
  Future<void> cancelIdleNudges() async {
    try {
      for (var k = 0; k < _idleSlots; k++) {
        await _local.cancel(_idleBaseId + k);
      }
    } catch (_) {}
  }

  /// Retailer push registration. Retailers are public.users rows but have no
  /// RLS grant to UPDATE users, so the staff `initialize()` path (which writes
  /// the token with a direct table update) silently saves nothing for them.
  /// This saves the token through a SECURITY DEFINER RPC instead.
  Future<void> registerRetailerToken() async {
    try {
      if (!_localInitialized) {
        await _local.initialize(
          const InitializationSettings(
            android: AndroidInitializationSettings('@mipmap/ic_launcher'),
          ),
        );
        _localInitialized = true;
      }

      final settings = await _messaging.requestPermission(
        alert: true,
        badge: true,
        sound: true,
      );
      if (settings.authorizationStatus == AuthorizationStatus.denied) return;

      final token = await _messaging.getToken();
      if (token != null) {
        await _supabase
            .rpc('retailer_save_fcm_token', params: {'p_token': token});
      }

      _messaging.onTokenRefresh.listen((t) async {
        try {
          await _supabase
              .rpc('retailer_save_fcm_token', params: {'p_token': t});
        } catch (_) {}
      });

      FirebaseMessaging.onMessage.listen(_handleForegroundMessage);
    } catch (_) {}
  }

  /// Send notification to a specific user via Supabase Edge Function.
  Future<void> sendToUser({
    required String targetUserId,
    required String title,
    required String body,
    Map<String, String>? data,
  }) async {
    try {
      print('FCM: invoking send-notification for user $targetUserId');
      final res = await _supabase.functions.invoke(
        'send-notification',
        body: {
          'userId': targetUserId,
          'title': title,
          'body': body,
          'data': data ?? {},
        },
      );
      print('FCM: response for $targetUserId status=${res.status} data=${res.data}');
    } catch (e, st) {
      print('FCM notify failed for $targetUserId: $e\n$st');
    }
  }
}

final notificationServiceProvider = Provider<NotificationService>((ref) {
  return NotificationService(
    Supabase.instance.client,
    ref.watch(appDatabaseProvider),
    ref,
  );
});
