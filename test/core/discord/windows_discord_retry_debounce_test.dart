import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/boot_network.dart';
import 'package:watch_app/core/discord/discord_sdk_gateway.dart';

const _channel = MethodChannel('zangetsu/discord_presence');

/// Windows: [DiscordSdkGateway.retryNow] restarts the native SDK client at
/// most once per [DiscordSdkGateway.retryDebounce], never while a start is
/// still being answered, and never while the SDK is connecting by itself.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];

  /// What the fake native side answers to `start`; null answers at once.
  Future<Object?> Function()? onStart;

  int starts() => calls.where((c) => c.method == 'start').length;

  /// A status line as the native side would report it.
  Future<void> status(String value) => messenger.handlePlatformMessage(
    _channel.name,
    const StandardMethodCodec().encodeMethodCall(MethodCall('status', value)),
    (_) {},
  );

  late DebugPrintCallback originalPrint;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    BootConnectivity.instance.offline.value = false;
    calls.clear();
    onStart = null;
    originalPrint = debugPrint;
    debugPrint = (message, {wrapWidth}) {};
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      if (call.method == 'start') return onStart?.call();
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    debugPrint = originalPrint;
    BootConnectivity.instance.offline.value = false;
    debugDefaultTargetPlatformOverride = null;
  });

  /// Runs [body] on fake time and puts the platform and log hooks back before
  /// the test binding checks them.
  void timedTest(String name, Future<void> Function(WidgetTester) body) {
    testWidgets(name, (tester) async {
      try {
        await body(tester);
      } finally {
        debugDefaultTargetPlatformOverride = null;
        debugPrint = originalPrint;
      }
    });
  }

  /// A Windows gateway on the test clock.
  DiscordSdkGateway build(WidgetTester tester) =>
      DiscordSdkGateway('fake-login', now: () => tester.binding.clock.now());

  timedTest('at most one retry per 30 s', (tester) async {
    final g = build(tester)..connect();
    await tester.pump();
    expect(starts(), 1);
    // Within 30 s of the first start: nothing, however often it is pushed.
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(seconds: 5));
      g.retryNow();
    }
    await tester.pump();
    expect(starts(), 1);
    await tester.pump(const Duration(seconds: 6)); // 31 s since the start
    g.retryNow();
    await tester.pump();
    expect(starts(), 2);
    // The retry itself counts as a start.
    await tester.pump(const Duration(seconds: 29));
    g.retryNow();
    await tester.pump();
    expect(starts(), 2);
    await tester.pump(const Duration(seconds: 2));
    g.retryNow();
    await tester.pump();
    expect(starts(), 3);
    await g.close();
  });

  timedTest('no retry while a start is still being answered', (tester) async {
    final gate = Completer<Object?>();
    onStart = () => gate.future;
    final g = build(tester)..connect();
    await tester.pump();
    expect(starts(), 1);
    await tester.pump(const Duration(seconds: 40));
    g.retryNow();
    await tester.pump();
    expect(starts(), 1);
    gate.complete(null);
    await tester.pump();
    onStart = null;
    g.retryNow();
    await tester.pump();
    expect(starts(), 2);
    await g.close();
  });

  timedTest('no retry while the SDK is connecting by itself', (tester) async {
    final g = build(tester)..connect();
    await tester.pump();
    await tester.pump(const Duration(seconds: 40));
    for (final state in [
      'Connecting',
      'Connected',
      'Reconnecting',
      'HttpWait',
    ]) {
      await status('connection:$state:error=0:detail=0');
      g.retryNow();
      await tester.pump();
      expect(starts(), 1, reason: state);
    }
    // Once it has given up, a retry goes through again.
    await status('connection:Disconnected:error=1:detail=0');
    g.retryNow();
    await tester.pump();
    expect(starts(), 2);
    await g.close();
  });

  for (final state in ['Reconnecting', 'HttpWait']) {
    timedTest('watchdog used up offline, then stuck in $state: '
        'a skipped retry still leads to a start', (tester) async {
      final g = build(tester)..connect();
      await tester.pump();
      await status('connection:Ready:error=0:detail=0');
      expect(starts(), 1);
      // The network drops; the SDK reconnects by itself and the watchdog
      // (60 s) fires while still offline, so it is used up.
      BootConnectivity.instance.offline.value = true;
      await status('connection:$state:error=0:detail=0');
      await tester.pump(const Duration(seconds: 61));
      expect(starts(), 1);
      // Back online while the SDK is still stuck: retryNow skips, but must
      // leave a timer behind.
      BootConnectivity.instance.offline.value = false;
      g.retryNow();
      await tester.pump();
      expect(starts(), 1);
      await tester.pump(const Duration(seconds: 61));
      expect(starts(), 2);
      await g.close();
    });
  }

  timedTest('watchdog used up offline, then a retry inside the debounce: '
      'a disconnected client still starts again', (tester) async {
    final g = build(tester)..connect();
    await tester.pump();
    expect(starts(), 1);
    await status('connection:Disconnected:error=1:detail=0'); // arms 10 s
    BootConnectivity.instance.offline.value = true;
    await tester.pump(const Duration(seconds: 11)); // fires offline
    await tester.pump(const Duration(seconds: 9)); // 20 s since the start
    expect(starts(), 1);
    BootConnectivity.instance.offline.value = false;
    g.retryNow(); // inside the 30 s debounce: skipped
    await tester.pump();
    expect(starts(), 1);
    await tester.pump(const Duration(seconds: 11));
    expect(starts(), 2);
    await g.close();
  });

  timedTest('phones: retryNow never starts anything', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final g = build(tester)..connect();
    await tester.pump();
    await tester.pump(const Duration(minutes: 1));
    g.retryNow();
    await tester.pump();
    expect(starts(), 1);
    await g.close();
  });
}
