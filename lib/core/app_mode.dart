/// Process-wide device-class flag, registered once in GetIt at startup and
/// read via `sl<AppMode>().isTv`. The Windows desktop app always registers
/// `isTv: false`, so every `if (isTv)` branch is skipped.
class AppMode {
  final bool isTv;
  const AppMode({required this.isTv});
}

bool resolveIsTvMode({
  required bool deviceIsTv,
  required bool forceTvPreview,
  required bool debugBuild,
}) => deviceIsTv || (debugBuild && forceTvPreview);
