/// Hardware volume keys as page-turn buttons.
///
/// Only phones have a volume rocker the reader can borrow, so on the Windows
/// desktop app both calls are no-ops. The class is kept so the reader's
/// existing calls compile unchanged and behave exactly as before (the old
/// code returned straight away on every non-Android platform).
class VolumeKeys {
  VolumeKeys._();

  /// Would start routing the volume keys to [onKey]; does nothing on Windows.
  static Future<void> enable(void Function(bool up) onKey) async {}

  /// Would give the volume keys back; does nothing on Windows.
  static Future<void> disable() async {}
}
