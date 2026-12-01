import 'package:flutter/widgets.dart';

/// Analytics entry point kept as a no-op on Windows.
///
/// The Windows app never set up Firebase, so every call here already did
/// nothing. The Firebase plugin is gone; this keeps the same API so callers
/// stay unchanged.
class Analytics {
  Analytics._();

  /// Always false on Windows: there is no analytics backend to send to.
  static bool enabled = false;

  static NavigatorObserver? _observer;

  /// Plain navigator observer (no screen-view logging on Windows).
  static NavigatorObserver get observer => _observer ??= NavigatorObserver();

  /// Logs a custom event. A no-op on Windows.
  static Future<void> log(String name, [Map<String, Object>? params]) async {}
}
