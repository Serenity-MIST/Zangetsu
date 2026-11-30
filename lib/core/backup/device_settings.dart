/// Which device made a backup, and which settings only fit the device that
/// saved them.
///
/// Windows writes [kBackupDeviceWindows] into each backup's `device` field.
/// Phone and TV builds write no such field (they build backups exactly as
/// upstream does), so a backup without it came from a phone, a TV or an older
/// app version.
library;

/// The `device` value a Windows backup carries.
const String kBackupDeviceWindows = 'windows';

/// The device type saved in a backup's `device` field, or null when the
/// backup has none (phone, TV or older version).
String? backupDevice(Map<String, dynamic> raw) {
  final v = raw['device'];
  return v is String && v.isNotEmpty ? v : null;
}

/// True when the backup in [raw] was made on a Windows PC, so its
/// appearance settings fit this device.
bool backupMadeOnWindows(Map<String, dynamic> raw) =>
    backupDevice(raw) == kBackupDeviceWindows;

/// Settings boxes that are wholly about how the app looks on the device that
/// saved them: accent and theme, UI font, navigation tabs, home rows, the
/// search layout and the preferred source that Auto Resolve tries first.
const Set<String> kAppearanceBoxes = {
  'theme_prefs',
  'app_font_prefs',
  'nav_prefs',
  'home_rows_prefs',
  'search_view_prefs',
  'zmode_source',
};

/// Appearance keys inside boxes that also hold ordinary settings: the home
/// banner, splash, active source and home catalogue in `app_prefs`; poster
/// style, hero style and trailer autoplay in `playback_prefs`; list
/// animations in `ui_prefs`. Key names ending in `*` match by prefix.
const Map<String, Set<String>> kAppearanceKeys = {
  'app_prefs': {
    'homeBannerStyle',
    'splashStyleId',
    'active_source',
    'homeCatalogueMode',
    'homeCatalogueSourceId',
  },
  'playback_prefs': {
    'poster*',
    'heroStyle',
    'qualityBadges',
    'autoplayTrailer',
    'trailerHd',
  },
  'ui_prefs': {'listAnimations', 'listAnimStyle'},
};

/// Phone and TV settings that mean nothing on Windows and are never applied
/// there: the Android external / native player, TV decoder, screen
/// orientation, picture-in-picture, mini player, gestures, the phone video
/// output and caches, and the Android launcher icon.
///
/// The seek step (`tvSeekSeconds`) and `keepScreenOn` are NOT listed: the
/// Windows player uses both (arrow keys / J / L / mouse Forward, and the
/// wakelock), and the Windows playback settings show them.
const Map<String, Set<String>> kPhoneOnlyKeys = {
  'playback_prefs': {
    'externalPlayerPackage',
    'externalPlayerLabel',
    'experimentalExoPlayer',
    'nativeTvPlayer',
    'tvDecoderMode',
    'tvSoftwareDecoding',
    'playerOrientation',
    'portraitVideoEdgeToEdge',
    'inAppMiniPlayer',
    'autoPip',
    'gestureControls',
    'swipeSeek',
    'videoOutput',
    'phone*',
  },
  'app_prefs': {'appIconId'},
};

/// True when [key] is listed in [patterns] (exactly, or by a `prefix*`).
bool _matches(Set<String>? patterns, String key) {
  if (patterns == null) return false;
  for (final p in patterns) {
    if (p.endsWith('*')
        ? key.startsWith(p.substring(0, p.length - 1))
        : key == p) {
      return true;
    }
  }
  return false;
}

/// True when setting [key] of box [box] is an appearance setting.
bool isAppearanceSetting(String box, String key) =>
    kAppearanceBoxes.contains(box) || _matches(kAppearanceKeys[box], key);

/// True when setting [key] of box [box] only applies to phones and TVs.
bool isPhoneOnlySetting(String box, String key) =>
    _matches(kPhoneOnlyKeys[box], key);

/// The settings bundle [data] (`{box: {key: value}}`) as a Windows restore
/// applies it: phone-only settings are always removed, and appearance
/// settings are removed unless [includeAppearance]. Boxes left empty are
/// dropped. [data] itself is not changed.
Map<String, dynamic> settingsForWindowsRestore(
  Map<String, dynamic> data, {
  required bool includeAppearance,
}) {
  final out = <String, dynamic>{};
  for (final entry in data.entries) {
    final box = entry.key;
    final values = entry.value;
    if (values is! Map) {
      out[box] = values;
      continue;
    }
    if (!includeAppearance && kAppearanceBoxes.contains(box)) continue;
    final kept = <String, dynamic>{};
    for (final e in values.entries) {
      final key = e.key.toString();
      if (isPhoneOnlySetting(box, key)) continue;
      if (!includeAppearance && isAppearanceSetting(box, key)) continue;
      kept[key] = e.value;
    }
    if (kept.isNotEmpty) out[box] = kept;
  }
  return out;
}
