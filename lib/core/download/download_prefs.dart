import 'download_host_cooldown.dart';
import 'package:hive/hive.dart';
import 'dart:io';
import '../desktop/desktop_storage.dart';
import 'package:file_picker/file_picker.dart';
import 'package:watch_app/core/hive/safe_box.dart';

/// Whether a stored download path is a SAF content:// URI (vs a plain file
/// path). Used to route delete through UriUtils instead of dart:io File.
bool isUriPath(String path) => path.startsWith('content://');

/// What to tell the user their downloads are going to. Private storage has a
/// name of its own; without this the UI would name a folder the files never
/// reach.
String downloadDestinationLabel({
  required bool keepPrivate,
  required String? locationLabel,
  required String publicFallback,
}) => keepPrivate ? 'Private (app storage)' : (locationLabel ?? publicFallback);

/// Persists the user's chosen download folder (a SAF tree URI) for MP4
/// downloads. Null = the default Downloads/Zangetsu location.
class DownloadPrefs {
  static Future<bool>? _folderPick;

  /// Why the last desktop folder pick was rejected (e.g. a read-only folder),
  /// or null when it succeeded or was cancelled. Shown by the location screen.
  String? lastFolderError;

  /// Test hook replacing the native Windows folder picker.
  static Future<String?> Function()? debugPickDirectory;

  /// Saves a desktop download directory chosen in-app; cancellation is false.
  /// A folder Zangetsu cannot write into is rejected (false, with
  /// [lastFolderError] set) so downloads never fail later for that reason.
  Future<bool> chooseDesktopFolder() async {
    lastFolderError = null;
    final pick = debugPickDirectory;
    final path = pick != null
        ? await pick()
        : await FilePicker.getDirectoryPath(
            dialogTitle: 'Choose where Zangetsu saves downloads',
          );
    if (path == null) return false;
    if (!await isWritableFolder(path)) {
      lastFolderError =
          "Zangetsu can't save files in $path. Choose another folder.";
      return false;
    }
    await setLocation(path, path);
    await setKeepPrivate(false);
    return true;
  }

  /// Creates [path] if needed and proves a file can be written and removed
  /// there. Protected folders (e.g. C:\Windows) and read-only drives fail.
  static Future<bool> isWritableFolder(String path) async {
    try {
      await Directory(path).create(recursive: true);
      final probe = File(
        '$path${Platform.pathSeparator}.zangetsu-write-test-${DateTime.now().microsecondsSinceEpoch}',
      );
      await probe.writeAsString('ok', flush: true);
      await probe.delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Windows default download folder (`Downloads\Zangetsu`), or null when the
  /// app storage layer has not resolved it (tests).
  static String? get windowsDefaultFolder => DesktopStorage.downloadsRoot;

  /// Whether new downloads already go to the platform default location.
  bool get isDefaultLocation {
    final current = locationUri;
    if (current == null || current.isEmpty) return true;
    final fallback = windowsDefaultFolder;
    return fallback != null && _samePath(current, fallback);
  }

  /// Case- and separator-insensitive Windows path comparison.
  static bool _samePath(String a, String b) {
    String norm(String s) =>
        s.replaceAll('/', r'\').replaceAll(RegExp(r'\\+$'), '').toLowerCase();
    return norm(a) == norm(b);
  }

  /// Back to the default location. On Windows that is the real default folder
  /// (`Downloads\Zangetsu`) applied immediately — not an empty value that
  /// would make the next download ask for a folder. Elsewhere it clears the
  /// custom folder, which means the shared Downloads/Zangetsu location.
  Future<void> resetToDefault() async {
    final fallback = windowsDefaultFolder;
    if (fallback != null) {
      await setLocation(fallback, fallback);
      return;
    }
    await setLocation(null, null);
  }

  /// Joins concurrent folder prompts when Windows lacks a usable filesystem path.
  Future<bool> ensureDesktopFolder() async {
    if (locationUri?.isNotEmpty == true && !isUriPath(locationUri!))
      return true;
    return await (_folderPick ??= chooseDesktopFolder().whenComplete(
      () => _folderPick = null,
    ));
  }

  static const String boxName = 'download_prefs';

  static Future<void> init() async {
    if (!Hive.isBoxOpen(boxName)) {
      await openBoxSafely(boxName);
      if (DesktopStorage.downloadsRoot != null) {
        final box = Hive.box(boxName);
        // Application-data upgrades must never reset an explicit download path.
        final existing = box.get('locationUri') as String?;
        if (existing == null || existing.isEmpty || isUriPath(existing)) {
          final path = DesktopStorage.downloadsRoot!;
          await box.put('locationUri', path);
          await box.put('locationLabel', path);
        }
      }
    }
  }

  Box get _box => Hive.box(boxName);

  /// Read a host-only, device-local cooldown without retaining stream URLs.
  DateTime? hostCooldownUntil(Uri url, {DateTime? now}) {
    if (url.host.isEmpty || (url.scheme != 'http' && url.scheme != 'https'))
      return null;
    final raw = _box.get('windowsHostCooldown:${url.host.toLowerCase()}');
    if (raw is! int ||
        raw <= (now ?? DateTime.now()).millisecondsSinceEpoch ||
        raw > 8640000000000000)
      return null;
    return DateTime.fromMillisecondsSinceEpoch(raw, isUtc: true);
  }

  /// Persist cooldown before another request; repeated hints cannot shorten it.
  Future<DateTime?> rememberHostCooldown(
    Uri url,
    String? retryAfter, {
    DateTime? now,
  }) async {
    if (url.host.isEmpty || (url.scheme != 'http' && url.scheme != 'https'))
      return null;
    final instant = now ?? DateTime.now();
    final requested = downloadRetryDeadline(retryAfter, instant);
    final previous = hostCooldownUntil(url, now: instant);
    final deadline = previous != null && previous.isAfter(requested)
        ? previous
        : requested;
    await _box.put(
      'windowsHostCooldown:${url.host.toLowerCase()}',
      deadline.millisecondsSinceEpoch,
    );
    return deadline;
  }

  /// The picked SAF directory tree URI, or null for the default location.
  String? get locationUri => _box.get('locationUri') as String?;

  /// A short human name for the picked folder (for the settings subtitle).
  String? get locationLabel => _box.get('locationLabel') as String?;

  Future<void> setLocation(String? uri, String? label) async {
    if (uri == null) {
      await _box.delete('locationUri');
      await _box.delete('locationLabel');
    } else {
      await _box.put('locationUri', uri);
      await _box.put('locationLabel', label);
    }
  }

  /// Keep finished video downloads in app-private storage instead of copying
  /// them to the public Downloads folder. Applies to NEW downloads only —
  /// files already downloaded stay where they are.
  ///
  /// Off by default: files in the private directory are invisible to every
  /// file manager and are deleted when the app is uninstalled.
  // Windows has no app-private download storage, so this is always off.
  bool get keepPrivate => false;

  Future<void> setKeepPrivate(bool value) => _box.put('keepPrivate', value);

  // ── Parallel downloads (CloudStream-style) ────────────────────────────────
  // Only the HLS path was serial (one episode at a time); MP4 already runs
  // concurrently via background_downloader. These govern the HLS worker pool.
  static const int parallelMin = 1;
  static const int parallelMax = 10;
  static const int connectionsMin = 1;
  static const int connectionsMax = 8;

  /// How many different episodes download at the same time. Default 3.
  int get parallelDownloads =>
      (_box.get('parallel') as int? ?? 3).clamp(parallelMin, parallelMax);

  Future<void> setParallelDownloads(int n) =>
      _box.put('parallel', n.clamp(parallelMin, parallelMax));

  /// Connections for HLS segments and range-capable Windows files. Default 4.
  /// Direct files use one connection when the host cannot safely split them.
  int get connectionsPerDownload => (_box.get('connections') as int? ?? 4)
      .clamp(connectionsMin, connectionsMax);

  Future<void> setConnectionsPerDownload(int n) =>
      _box.put('connections', n.clamp(connectionsMin, connectionsMax));
}
