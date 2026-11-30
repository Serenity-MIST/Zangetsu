/// Crash reporting entry point kept as a no-op on Windows.
///
/// The Windows app never set up Firebase, so reporting was always off and
/// every call already did nothing. The Crashlytics plugin is gone; this keeps
/// the same API so callers stay unchanged. The in-app `AppLogger` log is
/// still where crashes are recorded.
class CrashReports {
  CrashReports._();

  /// Always false on Windows: there is no crash backend to send to.
  static bool get enabled => false;

  /// Kept for API compatibility. Reporting stays off on Windows.
  static Future<void> enable() async {}

  /// Kept for API compatibility. Reporting is already off.
  static Future<void> disable() async {}

  /// Would record [error]. A no-op on Windows.
  static void record(Object error, StackTrace? stack, {bool fatal = false}) {}

  /// Would attach a breadcrumb to the next crash. A no-op on Windows.
  static void note(String message) {}

  /// Would attach a context key to the next crash. A no-op on Windows.
  static void setKey(String key, Object value) {}
}
