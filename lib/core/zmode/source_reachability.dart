import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

import '../hive/safe_box.dart';

/// One source's "could not be reached" mark: how many times in a row it
/// failed to connect, when it last did, and until when it stays marked.
@immutable
class SourceReachMark {
  /// Builds a mark from its three parts.
  const SourceReachMark({
    required this.strikes,
    required this.failedAt,
    required this.until,
  });

  /// Connection failures in a row, used for the backoff.
  final int strikes;

  /// When the latest connection failure happened.
  final DateTime failedAt;

  /// The mark holds until this moment; after it the source is retried.
  final DateTime until;

  /// The stored form, kept small on purpose.
  String toJson() => jsonEncode({
    's': strikes,
    'f': failedAt.millisecondsSinceEpoch,
    'u': until.millisecondsSinceEpoch,
  });

  /// Reads [toJson] back; null for anything it cannot make sense of.
  static SourceReachMark? fromJson(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final m = jsonDecode(raw);
      if (m is! Map) return null;
      final s = m['s'], f = m['f'], u = m['u'];
      if (s is! int || f is! int || u is! int) return null;
      return SourceReachMark(
        strikes: s,
        failedAt: DateTime.fromMillisecondsSinceEpoch(f),
        until: DateTime.fromMillisecondsSinceEpoch(u),
      );
    } catch (_) {
      return null;
    }
  }
}

/// Windows: remembers sources whose site could not be reached (a connection
/// timeout, a failed host lookup, a refused connection) so Auto Resolve stops
/// paying the full connect timeout for them on every sweep.
///
/// A tester's library had sites that were simply gone: each one burned an 8s
/// connection timeout per search, every sweep, so opening one show took over
/// ten seconds and pressing Play nearly thirty. A marked source is moved to
/// the END of automatic sweeps (never removed from them, and never reordered
/// among the others), and is retried normally once its mark runs out.
///
/// The mark grows with each failure in a row — [baseCooldown], doubled per
/// strike, capped at [maxCooldown] — and any successful answer clears it.
/// Kept in memory and, once [ensureLoaded] found the app's storage, in a
/// small Hive box, so a restart does not pay for the dead sites again.
///
/// Deliberately separate from `SourceHealthStore`: that store feeds the
/// Source Priority and Sources screens, and this one must not change what
/// they show. It only reorders automatic sweeps; a source the viewer chose
/// by hand is never skipped or moved because of it.
class SourceReachability {
  /// A store with its own memory. [now] is injectable for tests; [persist]
  /// false keeps it memory-only.
  SourceReachability({DateTime Function()? now, bool persist = true})
    : _now = now ?? DateTime.now,
      _persist = persist;

  /// The app-wide store shared by the source matcher and the playback
  /// resolver, so a failure seen by one reorders the other's next sweep.
  /// Memory-only under `flutter test`, so a test never writes the box by
  /// accident.
  static final SourceReachability instance = SourceReachability(
    persist: !Platform.environment.containsKey('FLUTTER_TEST'),
  );

  /// Hive box the marks are kept in between launches.
  static const String boxName = 'zmode_source_reach';

  /// First mark after a connection failure.
  static const Duration baseCooldown = Duration(minutes: 5);

  /// Longest a mark lasts, however many failures in a row.
  static const Duration maxCooldown = Duration(minutes: 30);

  /// A failure further apart than this from the previous one starts the
  /// backoff over instead of extending it.
  static const Duration strikeMemory = Duration(hours: 1);

  final DateTime Function() _now;
  final bool _persist;
  final Map<String, SourceReachMark> _marks = {};
  Box<String>? _box;
  Future<void>? _loading;

  /// True for an error that says the site itself could not be reached, as
  /// opposed to a site that answered badly. A slow answer (a receive
  /// timeout) is NOT one: that site is alive.
  static bool isUnreachableError(Object error) {
    if (error is SocketException) return true;
    final text = error.toString().toLowerCase();
    const signs = [
      'connection timeout',
      'connection error',
      'connection refused',
      'connection timed out',
      'failed host lookup',
      'network is unreachable',
      'no route to host',
      'socketexception',
    ];
    return signs.any(text.contains);
  }

  /// The cooldown for the [strikes]-th failure in a row.
  static Duration cooldownFor(int strikes) {
    final n = strikes < 1 ? 1 : (strikes > 11 ? 11 : strikes);
    final minutes = baseCooldown.inMinutes * (1 << (n - 1));
    return minutes >= maxCooldown.inMinutes
        ? maxCooldown
        : Duration(minutes: minutes);
  }

  /// Loads the marks saved by an earlier launch, once. Safe to call before
  /// every sweep: later calls return the same future. Does nothing for a
  /// memory-only store and never throws.
  Future<void> ensureLoaded() => _loading ??= _load();

  Future<void> _load() async {
    if (!_persist) return;
    try {
      final box = await openBoxSafely<String>(
        boxName,
      ).timeout(const Duration(seconds: 2));
      _box = box;
      final now = _now();
      final stale = <String>[];
      for (final key in box.keys) {
        if (key is! String) continue;
        final mark = SourceReachMark.fromJson(box.get(key));
        if (mark == null || now.difference(mark.failedAt) > strikeMemory) {
          stale.add(key);
          continue;
        }
        // A mark seen in this session is newer than the saved one.
        _marks.putIfAbsent(key, () => mark);
      }
      if (stale.isNotEmpty) unawaited(box.deleteAll(stale));
    } catch (e) {
      debugPrint('[source-reach] could not load saved marks: $e');
    }
  }

  /// The source could not be reached just now: marks it, or extends its
  /// mark with the next backoff step.
  void markUnreachable(String sourceId) {
    final now = _now();
    final prev = _marks[sourceId];
    final strikes =
        prev != null && now.difference(prev.failedAt) <= strikeMemory
        ? prev.strikes + 1
        : 1;
    final mark = SourceReachMark(
      strikes: strikes,
      failedAt: now,
      until: now.add(cooldownFor(strikes)),
    );
    _marks[sourceId] = mark;
    debugPrint(
      '[source-reach] $sourceId unreachable (strike $strikes) — moved to the '
      'end of automatic sweeps for ${cooldownFor(strikes).inMinutes}m',
    );
    _save(sourceId, mark);
  }

  /// The source answered: forgets any mark it had.
  void markReachable(String sourceId) {
    if (_marks.remove(sourceId) == null) return;
    debugPrint('[source-reach] $sourceId answered again — mark cleared');
    final box = _box;
    if (box != null && box.isOpen) {
      unawaited(box.delete(sourceId).catchError((Object _) {}));
    }
  }

  /// Whether [sourceId] is marked right now.
  bool isMarked(String sourceId) {
    final mark = _marks[sourceId];
    return mark != null && _now().isBefore(mark.until);
  }

  /// The current mark for [sourceId], expired or not; null when none.
  SourceReachMark? markOf(String sourceId) => _marks[sourceId];

  /// [items] with every marked one moved to the end. Both halves keep their
  /// own order, so the user's priority is unchanged among the reachable
  /// sources and among the marked ones. Ids in [keep] (chosen by hand) are
  /// never moved.
  List<T> deprioritize<T>(
    List<T> items,
    String Function(T) idOf, {
    Set<String> keep = const {},
  }) {
    final front = <T>[], back = <T>[];
    for (final item in items) {
      final id = idOf(item);
      (!keep.contains(id) && isMarked(id) ? back : front).add(item);
    }
    return back.isEmpty ? items : [...front, ...back];
  }

  /// Forgets every mark, in memory and on disk. For tests.
  @visibleForTesting
  void clear() {
    _marks.clear();
    final box = _box;
    if (box != null && box.isOpen) {
      unawaited(box.clear().then<void>((_) {}).catchError((Object _) {}));
    }
  }

  void _save(String sourceId, SourceReachMark mark) {
    final box = _box;
    if (box == null || !box.isOpen) return;
    unawaited(box.put(sourceId, mark.toJson()).catchError((Object _) {}));
  }
}
