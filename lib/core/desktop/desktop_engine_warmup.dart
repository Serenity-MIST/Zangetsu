import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../aniyomi/aniyomi_extension_service.dart';
import '../logging/app_logger.dart';
import '../mihon/mihon_extension_service.dart';
import 'cloudstream_runtime.dart';
import 'desktop_background_work.dart';
import 'extension_runtime.dart';

/// The Java engines the Windows app runs for extensions.
enum DesktopEngineKind {
  /// The CloudStream plugin engine.
  cloudStream,

  /// The Aniyomi / Mihon extension engine (one process for both).
  extensions,
}

/// What [DesktopEngineWarmup] needs from one engine. The real engines are
/// adapted in [DesktopEngineWarmup.instance]; tests pass fakes.
abstract interface class DesktopWarmEngine {
  /// Which engine this is.
  DesktopEngineKind get kind;

  /// Whether the user has sources installed for this engine.
  Future<bool> hasSources();

  /// True while the engine process is running.
  bool get isRunning;

  /// True while a call, a start or other work is running on the engine.
  bool get isBusy;

  /// When the engine was last used, or null before its first use.
  DateTime? get lastUsed;

  /// Starts the engine (joins a start already running). With [quiet] a
  /// failed start is only logged, never listed in the failure notice.
  Future<void> warmUp({bool quiet = false});

  /// Stops the engine when it has been unused for [idle] (measured at
  /// [now]) and nothing runs on it; true when it stopped.
  Future<bool> stopIfIdle(Duration idle, {DateTime? now});
}

/// Windows only: starts extension engines before they are needed and stops
/// them when they have been unused for a long time.
///
/// * After boot (once Home is up, after [bootDelay]) every engine the user
///   has sources for starts in the background, one at a time, so the first
///   search or episode does not wait for Java.
/// * Opening the Windows Sources page, or a restore about to install
///   sources, starts the engines that have no sources yet
///   ([warmForSetup]), so Install works at once.
/// * An engine nobody used for [idleLimit] is stopped to free its memory
///   (checked every [checkEvery]); never while it is busy, and never while
///   [keepAlive] says playback or a download is running. The next use
///   starts it again by itself.
///
/// Nothing here changes what is shown: a start that is still running is
/// simply joined by the next call, which shows its usual loading state.
class DesktopEngineWarmup {
  /// Creates a scheduler over [engines]. [keepAlive] reports work that must
  /// keep every engine running (defaults to "nothing"); [clock] is the time
  /// source (defaults to [DateTime.now]).
  DesktopEngineWarmup({
    required List<DesktopWarmEngine> engines,
    this.bootDelay = const Duration(seconds: 10),
    this.idleLimit = const Duration(minutes: 20),
    this.checkEvery = const Duration(minutes: 1),
    Future<bool> Function()? keepAlive,
    DateTime Function()? clock,
  }) : _engines = List.unmodifiable(engines),
       _keepAlive = keepAlive ?? (() async => false),
       _clock = clock ?? DateTime.now;

  /// Wait after Home appears before the background start, so the first
  /// screens draw and load without competing with Java.
  final Duration bootDelay;

  /// How long an engine may sit unused before it is stopped.
  final Duration idleLimit;

  /// How often the idle check runs.
  final Duration checkEvery;

  final List<DesktopWarmEngine> _engines;
  final Future<bool> Function() _keepAlive;
  final DateTime Function() _clock;

  /// Warm-ups run one after another, never two Java starts at once.
  Future<void> _queue = Future.value();

  Timer? _bootTimer;
  Timer? _idleTimer;
  bool _checkingIdle = false;

  /// The app's scheduler over the real engines (created on first use).
  static final DesktopEngineWarmup instance = DesktopEngineWarmup(
    engines: [_CloudStreamEngine(), _ExtensionEngine()],
    keepAlive: _playbackOrDownloadRunning,
  );

  /// True only in the real Windows app: tests (and a non-Windows target
  /// platform override) never start an engine from here.
  static bool get _enabled =>
      defaultTargetPlatform == TargetPlatform.windows &&
      Platform.isWindows &&
      Platform.environment['FLUTTER_TEST'] != 'true';

  /// Boot hook (Windows only): warms the engines the user has sources for
  /// once Home is up and starts the idle check. Safe to call more than once.
  static void scheduleAfterBoot() {
    if (_enabled) instance.start();
  }

  /// Sources page hook (Windows only): warms the engines that are not
  /// running yet, so a first Install does not wait for Java.
  static void sourcesPageOpened() {
    if (!_enabled) return;
    unawaited(instance.warmForSetup(DesktopEngineKind.values.toSet()));
  }

  /// Restore hook (Windows only): warms the engines whose sources the
  /// backup [data] is about to install, while the repos are still being
  /// looked up.
  static void beforeRestoreInstalls(Map<String, dynamic> data) {
    if (!_enabled) return;
    final kinds = kindsForBackup(data);
    if (kinds.isNotEmpty) unawaited(instance.warmForSetup(kinds));
  }

  /// Which engines a backup's source lists need: CloudStream for
  /// `csPlugins`, the extension engine for `aniyomiPkgs` / `mihonPkgs`.
  static Set<DesktopEngineKind> kindsForBackup(Map<String, dynamic> data) {
    bool listed(String key) {
      final value = data[key];
      return value is List && value.isNotEmpty;
    }

    return {
      if (listed('csPlugins')) DesktopEngineKind.cloudStream,
      if (listed('aniyomiPkgs') || listed('mihonPkgs'))
        DesktopEngineKind.extensions,
    };
  }

  /// Starts the boot warm-up timer and the periodic idle check (once).
  void start() {
    _bootTimer ??= Timer(bootDelay, () => unawaited(warmUsedEngines()));
    _idleTimer ??= Timer.periodic(
      checkEvery,
      (_) => unawaited(stopIdleEngines()),
    );
  }

  /// Stops the timers (tests and shutdown).
  void dispose() {
    _bootTimer?.cancel();
    _idleTimer?.cancel();
    _bootTimer = null;
    _idleTimer = null;
  }

  /// Warms every engine the user has sources for that is not running yet.
  Future<void> warmUsedEngines() async {
    for (final engine in _engines) {
      if (engine.isRunning || engine.isBusy) continue;
      bool used;
      try {
        used = await engine.hasSources();
      } catch (_) {
        used = false;
      }
      if (used) await _warm(engine);
    }
  }

  /// Warms the engines of [kinds] that are not running yet, sources or not.
  /// An engine with no sources yet warms quietly: if it cannot start, that
  /// is only logged, so opening the Sources page never raises the failure
  /// notice by itself (the first real use reports it as before).
  Future<void> warmForSetup(Set<DesktopEngineKind> kinds) async {
    for (final engine in _engines) {
      if (!kinds.contains(engine.kind)) continue;
      if (engine.isRunning || engine.isBusy) continue;
      bool used;
      try {
        used = await engine.hasSources();
      } catch (_) {
        used = false;
      }
      await _warm(engine, quiet: !used);
    }
  }

  /// Stops every engine that is idle past [idleLimit]. Does nothing while
  /// [keepAlive] reports playback or a download. Returns how many stopped.
  Future<int> stopIdleEngines() async {
    if (_checkingIdle) return 0;
    _checkingIdle = true;
    try {
      bool hold;
      try {
        hold = await _keepAlive();
      } catch (_) {
        hold = true; // Unsure: keep everything running.
      }
      if (hold) return 0;
      var stopped = 0;
      for (final engine in _engines) {
        if (!isIdle(engine)) continue;
        try {
          if (await engine.stopIfIdle(idleLimit, now: _clock())) {
            stopped++;
            _log('${engine.kind.name} engine stopped after being idle');
          }
        } catch (error) {
          _log('${engine.kind.name} idle stop failed: $error');
        }
      }
      return stopped;
    } finally {
      _checkingIdle = false;
    }
  }

  /// Whether [engine] is running, free and unused for [idleLimit]. An engine
  /// with no recorded use is never treated as idle.
  bool isIdle(DesktopWarmEngine engine) {
    if (!engine.isRunning || engine.isBusy) return false;
    final last = engine.lastUsed;
    if (last == null) return false;
    return _clock().difference(last) >= idleLimit;
  }

  /// Queues one warm-up behind the others; failures are logged only (the
  /// engine reports its own start failures as before, unless [quiet]).
  Future<void> _warm(DesktopWarmEngine engine, {bool quiet = false}) {
    final run = _queue.then((_) async {
      if (engine.isRunning) return;
      try {
        await engine.warmUp(quiet: quiet);
      } catch (error) {
        _log('${engine.kind.name} warm-up failed: $error');
      }
    });
    _queue = run;
    return run;
  }

  /// Writes one line to the app log (quietly skipped when it cannot).
  static void _log(String message) {
    try {
      AppLogger.instance.log('[engines] $message');
    } catch (_) {}
  }

  /// Keep-alive for the real app: a video is playing (the player holds the
  /// screen awake while it plays) or a download is running.
  static Future<bool> _playbackOrDownloadRunning() async {
    if (DesktopBackgroundWork.activeCount > 0) return true;
    try {
      return await WakelockPlus.enabled;
    } catch (_) {
      return true; // Unknown: keep the engines.
    }
  }
}

/// [DesktopWarmEngine] over the app's CloudStream engine.
class _CloudStreamEngine implements DesktopWarmEngine {
  DesktopCloudStream get _runtime => DesktopCloudStream.instance;

  @override
  DesktopEngineKind get kind => DesktopEngineKind.cloudStream;

  @override
  Future<bool> hasSources() => _runtime.hasInstalledPlugins();

  @override
  bool get isRunning => _runtime.isRunning;

  @override
  bool get isBusy => _runtime.isBusy;

  @override
  DateTime? get lastUsed => _runtime.lastUsed;

  @override
  Future<void> warmUp({bool quiet = false}) async {
    // Same runtime files as the extension engine; without them a start
    // can only fail, so a warm-up does not try.
    if (!DesktopExtensionRuntime.isAvailable) return;
    await _runtime.warmUp(quiet: quiet);
  }

  @override
  Future<bool> stopIfIdle(Duration idle, {DateTime? now}) =>
      _runtime.stopIfIdle(idle, now: now);
}

/// [DesktopWarmEngine] over the app's Aniyomi / Mihon engine.
class _ExtensionEngine implements DesktopWarmEngine {
  DesktopExtensionRuntime get _runtime => DesktopExtensionRuntime.instance;

  @override
  DesktopEngineKind get kind => DesktopEngineKind.extensions;

  @override
  Future<bool> hasSources() async {
    for (final name in [
      AniyomiExtensionService.installedBoxName,
      MihonExtensionService.installedBoxName,
    ]) {
      if (Hive.isBoxOpen(name) && Hive.box<dynamic>(name).isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  @override
  bool get isRunning => _runtime.isRunning;

  @override
  bool get isBusy => _runtime.isBusy;

  @override
  DateTime? get lastUsed => _runtime.lastUsed;

  @override
  Future<void> warmUp({bool quiet = false}) => _runtime.warmUp(quiet: quiet);

  @override
  Future<bool> stopIfIdle(Duration idle, {DateTime? now}) =>
      _runtime.stopIfIdle(idle, now: now);
}
