// Windows engine warm-up and idle shutdown (list 14): the scheduling logic
// with fake engines, plus the real CloudStream runtime's idle stop and
// transparent restart with a fake engine process (no Java needed).
import 'dart:async';
import 'dart:io';

import 'package:cs3_engine/cs3_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:path/path.dart' as p;
import 'package:watch_app/core/desktop/cloudstream_runtime.dart';
import 'package:watch_app/core/desktop/desktop_engine_warmup.dart';

/// A fake engine that records what the scheduler asked of it.
class _FakeEngine implements DesktopWarmEngine {
  _FakeEngine(this.kind, {this.sources = false, this.log});

  @override
  final DesktopEngineKind kind;

  /// Whether the user has sources for it.
  bool sources;

  /// Shared order of warm-ups across engines.
  final List<String>? log;

  @override
  bool isRunning = false;

  @override
  bool isBusy = false;

  @override
  DateTime? lastUsed;

  int warmUps = 0;
  int stops = 0;

  /// The quiet flag of each warm-up, in order.
  final List<bool> quietWarmUps = [];

  /// When set, a warm-up waits for it (to check one-at-a-time starts).
  Completer<void>? holdWarmUp;

  @override
  Future<bool> hasSources() async => sources;

  @override
  Future<void> warmUp({bool quiet = false}) async {
    log?.add('start ${kind.name}');
    warmUps++;
    quietWarmUps.add(quiet);
    await holdWarmUp?.future;
    isRunning = true;
    lastUsed = DateTime(2026, 1, 1, 12);
    log?.add('done ${kind.name}');
  }

  @override
  Future<bool> stopIfIdle(Duration idle, {DateTime? now}) async {
    stops++;
    isRunning = false;
    return true;
  }
}

/// The Dart that ships with the Flutter running this test, or null.
String? _flutterDart() {
  var dir = File(Platform.resolvedExecutable).parent;
  while (p.basename(dir.path) != 'cache' && dir.parent.path != dir.path) {
    dir = dir.parent;
  }
  final dart = File(
    p.join(dir.path, 'dart-sdk', 'bin', Platform.isWindows ? 'dart.exe' : 'dart'),
  );
  return dart.existsSync() ? dart.path : null;
}

void main() {
  group('DesktopEngineWarmup scheduling', () {
    test('boot warms only engines with sources, one at a time', () async {
      final log = <String>[];
      final cs = _FakeEngine(DesktopEngineKind.cloudStream, sources: true, log: log);
      final ext = _FakeEngine(DesktopEngineKind.extensions, sources: true, log: log);
      final hold = Completer<void>();
      cs.holdWarmUp = hold;
      final warmup = DesktopEngineWarmup(engines: [cs, ext]);
      final done = warmup.warmUsedEngines();
      await Future<void>.delayed(Duration.zero);
      // The second engine waits until the first finished starting.
      expect(log, ['start cloudStream']);
      hold.complete();
      await done;
      expect(log, [
        'start cloudStream',
        'done cloudStream',
        'start extensions',
        'done extensions',
      ]);

      final unused = _FakeEngine(DesktopEngineKind.cloudStream);
      await DesktopEngineWarmup(engines: [unused]).warmUsedEngines();
      expect(unused.warmUps, 0);
    });

    test('running or busy engines are not warmed again', () async {
      final running = _FakeEngine(DesktopEngineKind.cloudStream, sources: true)
        ..isRunning = true;
      final busy = _FakeEngine(DesktopEngineKind.extensions, sources: true)
        ..isBusy = true;
      final warmup = DesktopEngineWarmup(engines: [running, busy]);
      await warmup.warmUsedEngines();
      await warmup.warmForSetup(DesktopEngineKind.values.toSet());
      expect(running.warmUps, 0);
      expect(busy.warmUps, 0);
    });

    test('setup warms the asked engines even without sources', () async {
      final cs = _FakeEngine(DesktopEngineKind.cloudStream);
      final ext = _FakeEngine(DesktopEngineKind.extensions);
      final warmup = DesktopEngineWarmup(engines: [cs, ext]);
      await warmup.warmForSetup({DesktopEngineKind.extensions});
      expect(cs.warmUps, 0);
      expect(ext.warmUps, 1);
    });

    test('setup warms engines without sources quietly, used ones not', () async {
      final unused = _FakeEngine(DesktopEngineKind.cloudStream);
      final used = _FakeEngine(DesktopEngineKind.extensions, sources: true);
      await DesktopEngineWarmup(
        engines: [unused, used],
      ).warmForSetup(DesktopEngineKind.values.toSet());
      expect(unused.quietWarmUps, [true]);
      expect(used.quietWarmUps, [false]);

      // The boot warm-up only starts engines in use, never quietly.
      final boot = _FakeEngine(DesktopEngineKind.cloudStream, sources: true);
      await DesktopEngineWarmup(engines: [boot]).warmUsedEngines();
      expect(boot.quietWarmUps, [false]);
    });

    test('the backup lists pick the engines a restore needs', () {
      expect(DesktopEngineWarmup.kindsForBackup({}), isEmpty);
      expect(
        DesktopEngineWarmup.kindsForBackup({'csPlugins': [], 'mihonPkgs': []}),
        isEmpty,
      );
      expect(
        DesktopEngineWarmup.kindsForBackup({
          'csPlugins': [
            {'internalName': 'StreamPlay'},
          ],
        }),
        {DesktopEngineKind.cloudStream},
      );
      expect(
        DesktopEngineWarmup.kindsForBackup({
          'mihonPkgs': ['a'],
        }),
        {DesktopEngineKind.extensions},
      );
      expect(
        DesktopEngineWarmup.kindsForBackup({
          'csPlugins': [1],
          'aniyomiPkgs': ['b'],
        }),
        DesktopEngineKind.values.toSet(),
      );
    });

    test('only engines idle past the limit are stopped', () async {
      var now = DateTime(2026, 1, 1, 12);
      final idle = _FakeEngine(DesktopEngineKind.cloudStream)
        ..isRunning = true
        ..lastUsed = now.subtract(const Duration(minutes: 21));
      final recent = _FakeEngine(DesktopEngineKind.extensions)
        ..isRunning = true
        ..lastUsed = now.subtract(const Duration(minutes: 5));
      final warmup = DesktopEngineWarmup(engines: [idle, recent], clock: () => now);
      expect(await warmup.stopIdleEngines(), 1);
      expect(idle.stops, 1);
      expect(recent.stops, 0);

      // Exactly at the limit counts as idle; a later check stops it too.
      now = now.add(const Duration(minutes: 15));
      expect(await warmup.stopIdleEngines(), 1);
      expect(recent.stops, 1);
    });

    test('busy, never-used or stopped engines are never stopped', () async {
      final now = DateTime(2026, 1, 1, 12);
      final old = now.subtract(const Duration(hours: 2));
      final busy = _FakeEngine(DesktopEngineKind.cloudStream)
        ..isRunning = true
        ..isBusy = true
        ..lastUsed = old;
      final neverUsed = _FakeEngine(DesktopEngineKind.extensions)
        ..isRunning = true;
      final stopped = _FakeEngine(DesktopEngineKind.extensions)..lastUsed = old;
      final warmup = DesktopEngineWarmup(
        engines: [busy, neverUsed, stopped],
        clock: () => now,
      );
      expect(await warmup.stopIdleEngines(), 0);
      expect(busy.stops + neverUsed.stops + stopped.stops, 0);
    });

    test('playback or downloads keep every engine running', () async {
      final now = DateTime(2026, 1, 1, 12);
      final engine = _FakeEngine(DesktopEngineKind.cloudStream)
        ..isRunning = true
        ..lastUsed = now.subtract(const Duration(hours: 1));
      var playing = true;
      final warmup = DesktopEngineWarmup(
        engines: [engine],
        clock: () => now,
        keepAlive: () async => playing,
      );
      expect(await warmup.stopIdleEngines(), 0);
      // A keep-alive check that fails also keeps the engines.
      final unsure = DesktopEngineWarmup(
        engines: [engine],
        clock: () => now,
        keepAlive: () async => throw StateError('no answer'),
      );
      expect(await unsure.stopIdleEngines(), 0);
      expect(engine.stops, 0);
      playing = false;
      expect(await warmup.stopIdleEngines(), 1);
    });

    test('start waits the boot delay, then checks idleness periodically', () async {
      var now = DateTime(2026, 1, 1, 12);
      final engine = _FakeEngine(DesktopEngineKind.cloudStream, sources: true);
      final warmup = DesktopEngineWarmup(
        engines: [engine],
        bootDelay: const Duration(milliseconds: 300),
        idleLimit: const Duration(minutes: 20),
        checkEvery: const Duration(milliseconds: 100),
        clock: () => now,
      );
      addTearDown(warmup.dispose);
      warmup.start();
      warmup.start(); // A second call adds no second schedule.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(engine.warmUps, 0);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(engine.warmUps, 1);
      expect(engine.isRunning, isTrue);
      // Used at 12:00 (the fake warm-up): still running at 12:19.
      now = DateTime(2026, 1, 1, 12, 19);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(engine.stops, 0);
      now = DateTime(2026, 1, 1, 12, 20);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(engine.stops, 1);
    });

    test('the static hooks do nothing in tests and off Windows', () {
      // FLUTTER_TEST is set: no real engine may start from a test.
      DesktopEngineWarmup.scheduleAfterBoot();
      DesktopEngineWarmup.sourcesPageOpened();
      DesktopEngineWarmup.beforeRestoreInstalls({
        'csPlugins': [1],
      });
      expect(DesktopCloudStream.instance.isRunning, isFalse);
      expect(DesktopCloudStream.instance.isBusy, isFalse);
    });
  });

  group('DesktopCloudStream idle stop with a fake engine process', () {
    final dart = _flutterDart();
    final script = p.join(
      Directory.current.path,
      'test',
      'core',
      'desktop',
      'fake_cs3_engine.dart',
    );

    late Directory temp;
    setUp(() async {
      temp = await Directory.systemTemp.createTemp('cs3-idle-');
      Hive.init(temp.path);
      final box = await Hive.openBox<dynamic>('desktop_cs_plugins');
      final plugin = File(p.join(temp.path, 'Fake.cs3'))..writeAsStringSync('');
      await box.put('Fake@1@x', {
        'id': 'Fake@1@x',
        'path': plugin.path,
        'url': 'https://repo.example/Fake.cs3',
        'providers': [
          {'name': 'Fake', 'mainUrl': 'https://fake.example'},
        ],
      });
    });
    tearDown(() async {
      await Hive.close();
      try {
        await temp.delete(recursive: true);
      } catch (_) {}
    });

    test('warm-up starts it, an idle stop frees it, the next call restarts', () async {
      var starts = 0;
      final cs = DesktopCloudStream(
        dataDirectory: temp,
        relocatePluginPath: (path) => path,
        engineFactory: (path) {
          starts++;
          return Cs3Engine.start(
            dataDir: path,
            java: dart!,
            jvmArgs: [script, 'events'],
            assetsDirectory: temp.path,
          );
        },
      );
      addTearDown(cs.dispose);
      expect(await cs.hasInstalledPlugins(), isTrue);
      expect(cs.isRunning, isFalse);
      // The first start of a session may be cold: it gets the long limit.
      expect(cs.nextStartTimeout, DesktopCloudStream.firstStartTimeout);

      await cs.warmUp();
      expect(cs.isRunning, isTrue);
      expect(starts, 1);
      expect(cs.lastUsed, isNotNull);
      // A restart right after a crash keeps the short limit.
      expect(cs.nextStartTimeout, DesktopCloudStream.restartTimeout);

      // Used just now: not idle yet.
      expect(await cs.stopIfIdle(const Duration(minutes: 20)), isFalse);
      expect(cs.isRunning, isTrue);

      // Idle long enough: stopped.
      final later = DateTime.now().add(const Duration(minutes: 21));
      expect(
        await cs.stopIfIdle(const Duration(minutes: 20), now: later),
        isTrue,
      );
      expect(cs.isRunning, isFalse);
      // The restart after an idle stop may be cold again: long limit.
      expect(cs.nextStartTimeout, DesktopCloudStream.firstStartTimeout);

      // The next real call starts a fresh engine by itself.
      final links =
          await cs.call('loadLinks', {
                'name': 'Fake@1@x\u0001Fake',
                'data': 'ep1',
                'fast': true,
              })
              as Map<String, dynamic>;
      expect(links['sources'], isNotEmpty);
      expect(cs.isRunning, isTrue);
      expect(starts, 2);
      expect(cs.nextStartTimeout, DesktopCloudStream.restartTimeout);
    }, skip: dart == null ? 'Flutter\'s Dart SDK was not found' : false);

    test('a call in progress keeps the engine from an idle stop', () async {
      final cs = DesktopCloudStream(
        dataDirectory: temp,
        relocatePluginPath: (path) => path,
        engineFactory: (path) => Cs3Engine.start(
          dataDir: path,
          java: dart!,
          jvmArgs: [script, 'old'],
          assetsDirectory: temp.path,
        ),
      );
      addTearDown(cs.dispose);
      await cs.warmUp();
      // The old-style links call takes about 2.5 s in the fake engine.
      final pending = cs.call('loadLinks', {
        'name': 'Fake@1@x\u0001Fake',
        'data': 'ep1',
      });
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(cs.isBusy, isTrue);
      final later = DateTime.now().add(const Duration(hours: 1));
      expect(await cs.stopIfIdle(Duration.zero, now: later), isFalse);
      expect(cs.isRunning, isTrue);
      await pending;
      expect(cs.isBusy, isFalse);
    }, skip: dart == null ? 'Flutter\'s Dart SDK was not found' : false);
  });
}
