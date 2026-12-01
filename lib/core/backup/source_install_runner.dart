import 'dart:async';

/// The kind of extension a restore installs in its second, slow step on
/// Windows. Installs of one kind share a time-out counter: when that kind
/// times out twice in a row, its remaining installs are skipped.
enum SourceInstallKind { cloudStream, aniyomi, mihon, novel, mangayomi }

/// One source install queued by `SourcesBackup.planInstalls`.
///
/// [run] performs the install and returns true on success; returning false
/// or throwing both count as a failure.
class SourceInstallTask {
  /// Creates a queued install of [name] (shown in the progress line), with
  /// [failureLabel] used in the failure summary.
  const SourceInstallTask({
    required this.kind,
    required this.name,
    required this.failureLabel,
    required this.run,
  });

  /// Which group of installs this belongs to.
  final SourceInstallKind kind;

  /// Display name, e.g. 'Anikoto'.
  final String name;

  /// Failure text, e.g. 'Aniyomi extension: Anikoto'.
  final String failureLabel;

  /// Installs the source; true on success.
  final Future<bool> Function() run;
}

/// The installs a restore still has to do, plus the items it could not even
/// queue (for example a source missing from every repo index).
class SourceInstallPlan {
  /// Creates a plan of [tasks] with the already-known [failures].
  const SourceInstallPlan({required this.tasks, required this.failures});

  /// Installs to run, in order.
  final List<SourceInstallTask> tasks;

  /// Items that already failed while planning.
  final List<String> failures;
}

/// Where a running install queue is: [done] of [total] finished, and the
/// [current] source being installed (null before the first and after the
/// last).
class SourceInstallProgress {
  /// Creates a progress snapshot.
  const SourceInstallProgress({
    required this.done,
    required this.total,
    this.current,
  });

  /// Finished installs (success or failure).
  final int done;

  /// All installs in the queue.
  final int total;

  /// The install in progress, if any.
  final String? current;
}

/// Cancel switch for [runSourceInstalls]. Cancelling stops the queue at once:
/// the install in progress is abandoned (it may still finish in the
/// background) and the rest are not started.
class SourceInstallCancel {
  final Completer<void> _cancelled = Completer<void>();

  /// True once [cancel] was called.
  bool get isCancelled => _cancelled.isCompleted;

  /// Completes when [cancel] is called.
  Future<void> get whenCancelled => _cancelled.future;

  /// Stops the queue.
  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }
}

/// Outcome of [runSourceInstalls].
class SourceInstallSummary {
  /// Creates a summary.
  const SourceInstallSummary({
    required this.total,
    required this.installed,
    required this.failures,
    required this.cancelled,
  });

  /// Installs that were queued.
  final int total;

  /// Installs that succeeded.
  final int installed;

  /// One line per source that was not installed, with the reason in
  /// brackets when it was not a plain failure.
  final List<String> failures;

  /// True when the user pressed Cancel.
  final bool cancelled;
}

/// Outcome of one install attempt inside [runSourceInstalls].
enum _Attempt { ok, failed, timedOut, cancelled }

/// Runs [tasks] one by one with a time limit of [perItemTimeout] each.
///
/// When [maxConsecutiveTimeouts] installs of the same kind time out in a
/// row, the remaining installs of that kind are skipped (a dead repo or
/// runtime would otherwise cost the full time limit for every item).
/// [cancel] stops the queue; [onProgress] is called before each install and
/// once at the end. Never throws.
Future<SourceInstallSummary> runSourceInstalls(
  List<SourceInstallTask> tasks, {
  Duration perItemTimeout = const Duration(seconds: 90),
  int maxConsecutiveTimeouts = 2,
  SourceInstallCancel? cancel,
  void Function(SourceInstallProgress progress)? onProgress,
}) async {
  final failures = <String>[];
  final timeoutsInARow = <SourceInstallKind, int>{};
  final stoppedKinds = <SourceInstallKind>{};
  var installed = 0;
  var cancelled = false;

  for (var i = 0; i < tasks.length; i++) {
    final task = tasks[i];
    if (cancelled || (cancel?.isCancelled ?? false)) {
      cancelled = true;
      failures.add('${task.failureLabel} (cancelled)');
      continue;
    }
    if (stoppedKinds.contains(task.kind)) {
      failures.add('${task.failureLabel} (skipped after time-outs)');
      continue;
    }
    onProgress?.call(
      SourceInstallProgress(done: i, total: tasks.length, current: task.name),
    );
    final attempt = await _attempt(task, perItemTimeout, cancel);
    switch (attempt) {
      case _Attempt.ok:
        installed++;
        timeoutsInARow[task.kind] = 0;
      case _Attempt.failed:
        failures.add(task.failureLabel);
        timeoutsInARow[task.kind] = 0;
      case _Attempt.timedOut:
        failures.add('${task.failureLabel} (timed out)');
        final n = (timeoutsInARow[task.kind] ?? 0) + 1;
        timeoutsInARow[task.kind] = n;
        if (n >= maxConsecutiveTimeouts) stoppedKinds.add(task.kind);
      case _Attempt.cancelled:
        cancelled = true;
        failures.add('${task.failureLabel} (cancelled)');
    }
  }
  onProgress?.call(
    SourceInstallProgress(done: tasks.length, total: tasks.length),
  );
  return SourceInstallSummary(
    total: tasks.length,
    installed: installed,
    failures: failures,
    cancelled: cancelled,
  );
}

/// Runs one [task], racing it against its time limit and [cancel].
Future<_Attempt> _attempt(
  SourceInstallTask task,
  Duration timeout,
  SourceInstallCancel? cancel,
) async {
  final done = Completer<_Attempt>();
  void finish(_Attempt a) {
    if (!done.isCompleted) done.complete(a);
  }

  final timer = Timer(timeout, () => finish(_Attempt.timedOut));
  unawaited(cancel?.whenCancelled.then((_) => finish(_Attempt.cancelled)));
  unawaited(
    Future<bool>.sync(task.run).then(
      (ok) => finish(ok ? _Attempt.ok : _Attempt.failed),
      onError: (Object _) => finish(_Attempt.failed),
    ),
  );
  final result = await done.future;
  timer.cancel();
  return result;
}
