import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/aniyomi/aniyomi_call_gate.dart';

/// Runs one gated call for [gate] under [ticket] (or none), noting its
/// [name] in [started] when it gets a slot.
Future<String?> _call(
  AniyomiCallGate gate,
  String name,
  List<String> started, {
  AniyomiCallTicket? ticket,
  Future<String?>? answer,
}) {
  Future<String?> body() => gate.run(name, () {
    started.add(name);
    return answer ?? Future.value(name);
  });
  return ticket == null ? body() : AniyomiCallGate.runWith(ticket, body);
}

void main() {
  test(
    'a player call waiting for a slot goes before background calls',
    () async {
      final gate = AniyomiCallGate(maxParallel: 1, playerReserve: 0);
      final started = <String>[];
      final hold = Completer<String?>();
      final background = AniyomiCallTicket(AniyomiCallPriority.background);
      final player = AniyomiCallTicket(AniyomiCallPriority.player);

      final busy = _call(gate, 'busy', started, answer: hold.future);
      final bg1 = _call(gate, 'bg1', started, ticket: background);
      final bg2 = _call(gate, 'bg2', started, ticket: background);
      final normal = _call(gate, 'normal', started);
      final play = _call(gate, 'play', started, ticket: player);
      await Future<void>.delayed(Duration.zero);
      expect(started, ['busy']);
      expect(gate.waiting, 4);

      hold.complete('busy');
      await Future.wait([busy, bg1, bg2, normal, play]);
      expect(started, ['busy', 'play', 'normal', 'bg1', 'bg2']);
    },
  );

  test(
    'a player call starts on its reserved slot while background calls hold every normal one',
    () async {
      final gate = AniyomiCallGate(maxParallel: 1);
      final started = <String>[];
      final hold = Completer<String?>();
      final background = AniyomiCallTicket(AniyomiCallPriority.background);
      final player = AniyomiCallTicket(AniyomiCallPriority.player);

      final busy = _call(
        gate,
        'busy',
        started,
        ticket: background,
        answer: hold.future,
      );
      final bg = _call(gate, 'bg', started, ticket: background);
      final play = _call(gate, 'play', started, ticket: player);
      await Future<void>.delayed(Duration.zero);
      expect(started, ['busy', 'play']);
      expect(gate.waiting, 1);

      hold.complete('busy');
      await Future.wait([busy, bg, play]);
      expect(started, ['busy', 'play', 'bg']);
    },
  );

  test(
    'cancelling a ticket drops its waiting calls without sending them',
    () async {
      final gate = AniyomiCallGate(maxParallel: 1, playerReserve: 0);
      final started = <String>[];
      final hold = Completer<String?>();
      final warmup = AniyomiCallTicket(AniyomiCallPriority.background);

      final busy = _call(gate, 'busy', started, answer: hold.future);
      final dropped = _call(gate, 'warm', started, ticket: warmup);
      await Future<void>.delayed(Duration.zero);
      expect(gate.waiting, 1);

      warmup.cancel();
      expect(await dropped, isNull);
      expect(gate.waiting, 0);

      hold.complete('busy');
      await busy;
      expect(started, ['busy']);
      expect(gate.running, 0);
    },
  );

  test('a call joined by a requester that stays is not dropped', () async {
    final gate = AniyomiCallGate(maxParallel: 1);
    final started = <String>[];
    final hold = Completer<String?>();
    final warmup = AniyomiCallTicket(AniyomiCallPriority.background);
    final player = AniyomiCallTicket(AniyomiCallPriority.player);

    final busy = _call(gate, 'busy', started, answer: hold.future);
    final warm = _call(gate, 'getVideoList x', started, ticket: warmup);
    final joined = _call(gate, 'getVideoList x', started, ticket: player);
    await Future<void>.delayed(Duration.zero);

    warmup.cancel();
    hold.complete('busy');
    await busy;
    expect(await joined, 'getVideoList x');
    expect(await warm, 'getVideoList x');
    expect(started, ['busy', 'getVideoList x']);
  });

  test('a promoted ticket moves its waiting calls up the queue', () async {
    final gate = AniyomiCallGate(maxParallel: 1);
    final started = <String>[];
    final hold = Completer<String?>();
    final warmup = AniyomiCallTicket(AniyomiCallPriority.background);

    final busy = _call(gate, 'busy', started, answer: hold.future);
    final warm = _call(gate, 'warm', started, ticket: warmup);
    final normal = _call(gate, 'normal', started);
    await Future<void>.delayed(Duration.zero);

    warmup.promote(AniyomiCallPriority.player);
    expect(warmup.priority, AniyomiCallPriority.player);
    // Never lowered again.
    warmup.promote(AniyomiCallPriority.background);
    expect(warmup.priority, AniyomiCallPriority.player);

    hold.complete('busy');
    await Future.wait([busy, warm, normal]);
    expect(started, ['busy', 'warm', 'normal']);
  });

  test('calls without a ticket keep the old first-come order', () async {
    final gate = AniyomiCallGate(maxParallel: 1);
    final started = <String>[];
    final hold = Completer<String?>();
    final busy = _call(gate, 'busy', started, answer: hold.future);
    final a = _call(gate, 'a', started);
    final b = _call(gate, 'b', started);
    hold.complete('busy');
    await Future.wait([busy, a, b]);
    expect(started, ['busy', 'a', 'b']);
  });
}
