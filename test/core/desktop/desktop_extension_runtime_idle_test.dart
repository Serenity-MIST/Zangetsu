// Windows Aniyomi / Mihon engine warm-up and idle shutdown (list 14): the
// real DesktopExtensionRuntime with its Java start replaced by a fake
// process and a local HTTP server standing in for the engine.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/desktop/extension_load_failures.dart';
import 'package:watch_app/core/desktop/extension_runtime.dart';

/// A stand-in for the engine process: kill() lets it exit, unless the test
/// holds the exit to check that a new start waits for it.
class _FakeProcess implements Process {
  final _exit = Completer<int>();

  /// When set, kill() waits for it before the process "exits".
  Completer<void>? holdExit;

  /// How often kill() was called.
  int kills = 0;

  @override
  Future<int> get exitCode => _exit.future;

  /// Whether the process has exited.
  bool get exited => _exit.isCompleted;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    kills++;
    final hold = holdExit;
    if (hold == null) {
      if (!_exit.isCompleted) _exit.complete(0);
    } else {
      unawaited(
        hold.future.then((_) {
          if (!_exit.isCompleted) _exit.complete(0);
        }),
      );
    }
    return true;
  }

  @override
  int get pid => 0;

  @override
  Stream<List<int>> get stdout => const Stream.empty();

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  @override
  IOSink get stdin => throw UnsupportedError('no stdin');
}

void main() {
  final runtime = DesktopExtensionRuntime.instance;
  final later = DateTime.now().add(const Duration(hours: 1));

  setUp(() {
    ExtensionLoadFailures.debugReset();
    DesktopExtensionRuntime.debugAvailableOverride = true;
  });

  tearDown(() async {
    // Leave the shared runtime stopped for the next test.
    await runtime.stopIfIdle(Duration.zero, now: later);
    runtime.debugStartEngine = null;
    DesktopExtensionRuntime.debugAvailableOverride = null;
    ExtensionLoadFailures.debugReset();
  });

  test('a warm-up does nothing while the engine files are missing', () async {
    DesktopExtensionRuntime.debugAvailableOverride = false;
    var starts = 0;
    runtime.debugStartEngine = () async {
      starts++;
      return (process: _FakeProcess(), port: 1, token: 'k');
    };
    await runtime.warmUp();
    expect(starts, 0);
    expect(runtime.isRunning, isFalse);
    expect(ExtensionLoadFailures.failures.value, isEmpty);
  });

  test('warm-up starts it; only an idle, free engine is stopped', () async {
    final process = _FakeProcess();
    runtime.debugStartEngine = () async =>
        (process: process, port: 1, token: 'k');
    await runtime.warmUp();
    expect(runtime.isRunning, isTrue);
    expect(runtime.isBusy, isFalse);
    final used = runtime.lastUsed;
    expect(used, isNotNull);

    // Used just now: the recent-use guard keeps it.
    expect(await runtime.stopIfIdle(const Duration(minutes: 20)), isFalse);
    expect(process.kills, 0);
    expect(runtime.isRunning, isTrue);

    // Unused past the limit: stopped and the process ended.
    expect(
      await runtime.stopIfIdle(
        const Duration(minutes: 20),
        now: used!.add(const Duration(minutes: 20)),
      ),
      isTrue,
    );
    expect(process.kills, 1);
    expect(process.exited, isTrue);
    expect(runtime.isRunning, isFalse);
    // Nothing left to stop.
    expect(await runtime.stopIfIdle(Duration.zero, now: later), isFalse);
  });

  test('a call in progress keeps the engine from an idle stop', () async {
    final reply = Completer<void>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      await utf8.decoder.bind(request).join();
      await reply.future;
      request.response
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'result': 'ok'}));
      await request.response.close();
    });
    runtime.debugStartEngine = () async =>
        (process: _FakeProcess(), port: server.port, token: 'k');
    await runtime.warmUp();

    final call = runtime.invoke('mihon', 'getPageList', {'id': 1});
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(runtime.isBusy, isTrue);
    expect(await runtime.stopIfIdle(Duration.zero, now: later), isFalse);
    expect(runtime.isRunning, isTrue);

    reply.complete();
    expect(await call, 'ok');
    expect(runtime.isBusy, isFalse);
    // The call just finished: it counts as recent use.
    expect(await runtime.stopIfIdle(const Duration(minutes: 20)), isFalse);
    expect(await runtime.stopIfIdle(Duration.zero, now: later), isTrue);
  });

  test('a start after an idle stop waits for the old process to exit', () async {
    final old = _FakeProcess()..holdExit = Completer<void>();
    final oldExitedAtStart = <bool>[];
    var first = true;
    runtime.debugStartEngine = () async {
      if (first) {
        first = false;
        return (process: old, port: 1, token: 'k');
      }
      oldExitedAtStart.add(old.exited);
      return (process: _FakeProcess(), port: 1, token: 'k');
    };
    await runtime.warmUp();

    final stopping = runtime.stopIfIdle(Duration.zero, now: later);
    await Future<void>.delayed(Duration.zero);
    expect(runtime.isRunning, isFalse);
    final restart = runtime.ensureStarted();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    // The old engine has not exited yet: no second engine has started.
    expect(oldExitedAtStart, isEmpty);
    old.holdExit!.complete();
    expect(await stopping, isTrue);
    await restart;
    expect(oldExitedAtStart, [true]);
    expect(runtime.isRunning, isTrue);
  });

  test('a quiet warm-up that fails is not listed in the notice', () async {
    runtime.debugStartEngine = () async => throw StateError('no java');
    await expectLater(runtime.warmUp(quiet: true), throwsStateError);
    expect(ExtensionLoadFailures.failures.value, isEmpty);
    expect(runtime.isBusy, isFalse);

    // A real use still reports it exactly as before.
    await expectLater(runtime.ensureStarted(), throwsStateError);
    expect(
      ExtensionLoadFailures.failures.value.map((f) => f.name),
      ['Aniyomi / Mihon engine'],
    );
  });

  test('a real call joining a quiet warm-up makes its failure listed', () async {
    final fail = Completer<void>();
    runtime.debugStartEngine = () async {
      await fail.future;
      throw StateError('no java');
    };
    final warm = runtime.warmUp(quiet: true);
    await Future<void>.delayed(Duration.zero);
    final real = runtime.ensureStarted();
    fail.complete();
    await expectLater(warm, throwsStateError);
    await expectLater(real, throwsStateError);
    expect(
      ExtensionLoadFailures.failures.value.map((f) => f.name),
      ['Aniyomi / Mihon engine'],
    );
  });
}
