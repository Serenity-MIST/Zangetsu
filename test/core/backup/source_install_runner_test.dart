// The Windows restore's source install queue: per-item time limit, stopping
// a group after two time-outs in a row, Cancel, and progress.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/backup/source_install_runner.dart';

/// A queued install of [name] that resolves with [result] after [delay], or
/// never when [hang] is set.
SourceInstallTask _task(
  String name, {
  SourceInstallKind kind = SourceInstallKind.aniyomi,
  bool result = true,
  bool hang = false,
  bool throws = false,
  Duration delay = Duration.zero,
  List<String>? started,
}) => SourceInstallTask(
  kind: kind,
  name: name,
  failureLabel: 'Ext: $name',
  run: () async {
    started?.add(name);
    if (hang) return Completer<bool>().future;
    await Future<void>.delayed(delay);
    if (throws) throw StateError('install failed');
    return result;
  },
);

void main() {
  test('counts successes and lists plain failures', () async {
    final summary = await runSourceInstalls([
      _task('A'),
      _task('B', result: false),
      _task('C', throws: true),
    ], perItemTimeout: const Duration(seconds: 5));
    expect(summary.total, 3);
    expect(summary.installed, 1);
    expect(summary.failures, ['Ext: B', 'Ext: C']);
    expect(summary.cancelled, isFalse);
  });

  test('two time-outs in a row stop that group but not the others', () async {
    final started = <String>[];
    final summary = await runSourceInstalls([
      _task('A1', hang: true, started: started),
      _task('A2', hang: true, started: started),
      _task('A3', started: started),
      _task('C1', kind: SourceInstallKind.cloudStream, started: started),
    ], perItemTimeout: const Duration(milliseconds: 30));
    expect(started, ['A1', 'A2', 'C1']);
    expect(summary.installed, 1);
    expect(summary.failures, [
      'Ext: A1 (timed out)',
      'Ext: A2 (timed out)',
      'Ext: A3 (skipped after time-outs)',
    ]);
  });

  test('a success between time-outs resets the counter', () async {
    final summary = await runSourceInstalls([
      _task('A1', hang: true),
      _task('A2'),
      _task('A3', hang: true),
      _task('A4'),
    ], perItemTimeout: const Duration(milliseconds: 30));
    expect(summary.installed, 2);
    expect(summary.failures, ['Ext: A1 (timed out)', 'Ext: A3 (timed out)']);
  });

  test('Cancel stops the current install and the rest at once', () async {
    final cancel = SourceInstallCancel();
    final started = <String>[];
    final run = runSourceInstalls(
      [
        _task('A', started: started),
        _task('B', hang: true, started: started),
        _task('C', started: started),
      ],
      perItemTimeout: const Duration(minutes: 5),
      cancel: cancel,
      onProgress: (p) {
        if (p.current == 'B') {
          scheduleMicrotask(cancel.cancel);
        }
      },
    );
    final summary = await run.timeout(const Duration(seconds: 5));
    expect(started, ['A', 'B']);
    expect(summary.cancelled, isTrue);
    expect(summary.installed, 1);
    expect(summary.failures, ['Ext: B (cancelled)', 'Ext: C (cancelled)']);
  });

  test('reports progress before each install and at the end', () async {
    final seen = <String>[];
    await runSourceInstalls([
      _task('Anikoto'),
      _task('Other'),
    ], onProgress: (p) => seen.add('${p.done}/${p.total} ${p.current}'));
    expect(seen, ['0/2 Anikoto', '1/2 Other', '2/2 null']);
  });
}
