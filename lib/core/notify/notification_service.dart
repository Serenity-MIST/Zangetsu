import 'dart:async';

import '../desktop/desktop_native.dart';
import '../desktop/desktop_prefs.dart';
import 'notification_router.dart';
import '../../l10n/l10n.dart';

/// Windows notifications for the app.
///
/// "New episode" alerts: the app checks while it is open and raises its own
/// notification through DesktopNative (the runner's tray balloon, shown as a
/// toast). Clicking one restores the window and opens the announced title.
/// Source-update and push-broadcast notifications were phone-only and are
/// no-ops on Windows; their methods stay so callers need no changes.
class NotificationService {
  NotificationService._();
  static final NotificationService instance = NotificationService._();

  bool _inited = false;

  /// Clicks on our notifications (from DesktopNative). Kept so the listener is
  /// installed once.
  StreamSubscription<String?>? _desktopClicks;

  /// Windows always shows new-episode alerts itself: the in-app inbox always,
  /// plus a Windows notification when the setting is on.
  Future<bool> get canShowAlerts async => true;

  /// Install the DesktopNative click listener (once).
  Future<void> init() async {
    if (_inited) return;
    // Windows notifications come from the native runner (DesktopNative);
    // a click restores the window and opens the title it announced.
    _desktopClicks ??= DesktopNative.notificationClicks.listen(
      (payload) => openShowFromNotification(payload),
    );
    _inited = true;
  }

  /// Wire notification clicks. Call once the navigator is ready. Windows only
  /// needs its click listener, which [init] installs.
  Future<void> handleLaunch() async {
    await init();
  }

  /// Notify that [title] has a new episode ([episode]). [id] is kept for API
  /// compatibility. [payload] carries "sourceId|url" for click handling.
  /// [reading] picks the wording, so the text doesn't call a chapter an
  /// episode.
  ///
  /// Returns true when an alert was actually raised, so the checker only
  /// records the new count when someone was told (track-6).
  Future<bool> showNewEpisode({
    required int id,
    required String title,
    required int episode,
    String? payload,
    bool reading = false,
  }) async {
    // Off in Settings > Window & system: the in-app inbox still gets it.
    if (!DesktopPrefs.newEpisodeAlerts) return false;
    if (!_inited) await init();
    await DesktopNative.showNotification(
      title: title,
      body: reading
          ? appL10n.chapterIsOut('$episode')
          : appL10n.episodeIsOut('$episode'),
      payload: payload,
    );
    return true;
  }

  /// Source-update notifications were Android-only; a no-op on Windows (the
  /// badges/Update buttons live on the Sources screen).
  Future<void> showSourceUpdates({required int count}) async {}

  /// Push broadcast notifications were Android-only; a no-op on Windows.
  Future<void> showMessage({
    required int id,
    required String title,
    required String body,
    String? imageUrl,
    String? payload,
  }) async {}
}
