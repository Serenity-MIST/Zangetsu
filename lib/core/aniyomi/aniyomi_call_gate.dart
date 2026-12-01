import 'dart:async';

import 'package:flutter/foundation.dart';

/// How urgent a gated Aniyomi call is. Waiting calls are handed a free slot
/// highest level first, and in arrival order within one level.
enum AniyomiCallPriority {
  /// Speculative work nobody is waiting on yet, such as the show page's
  /// hidden warm-up of the episode the Play button would start.
  background,

  /// Everything that does not say otherwise (show page lists, downloads).
  normal,

  /// The player's own source search: a viewer is looking at a loading screen.
  player,
}

/// Windows only: the requester behind one or more gated Aniyomi calls.
///
/// Code that wants its calls ranked (or able to be dropped) runs inside
/// [AniyomiCallGate.runWith] with a ticket; every gated call made in that zone
/// carries it. The ticket is mutable on purpose: a background warm-up that
/// the player then joins is [promote]d, and its calls still in the queue move
/// up with it. [cancel] drops the calls that have not started yet (a call that
/// already runs in the engine cannot be recalled and simply finishes).
class AniyomiCallTicket {
  /// A ticket at [priority].
  AniyomiCallTicket(this._priority);

  AniyomiCallPriority _priority;
  bool _cancelled = false;
  final Set<VoidCallback> _listeners = {};

  /// The level this ticket's waiting calls queue at.
  AniyomiCallPriority get priority => _priority;

  /// True once [cancel] ran.
  bool get cancelled => _cancelled;

  /// Raises the ticket to [to]. Never lowers it.
  void promote(AniyomiCallPriority to) {
    if (_cancelled || to.index <= _priority.index) return;
    _priority = to;
  }

  /// Drops every call of this ticket still waiting for a slot. Each of them
  /// answers null without reaching the engine, unless another requester that
  /// was not cancelled joined the same call.
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final l in _listeners.toList()) {
      l();
    }
  }
}

/// Windows only: keeps heavy Aniyomi calls from starving each other.
///
/// On Windows every Aniyomi source runs inside one companion extension
/// engine. A playback sweep asks three Aniyomi sources at once, and a named
/// lookup that just ran out of budget is often still running, so four or
/// more episode-list and video-list requests piled onto the one engine and
/// all of them ran past their limits together. This gate:
///
/// * lets at most [maxParallel] of those calls run at a time; the rest wait
///   their turn, so the first ones finish instead of all crawling;
/// * hands a free slot to the most urgent waiting call first (see
///   [AniyomiCallPriority]): the player's search never waits behind the show
///   page's hidden warm-up;
/// * joins a call that is identical to one already running (same method and
///   arguments) to that running call instead of sending it twice;
/// * drops waiting calls whose requester went away (see
///   [AniyomiCallTicket.cancel]).
class AniyomiCallGate {
  /// A gate with [maxParallel] slots and a [callTimeout] per call.
  AniyomiCallGate({
    this.maxParallel = 2,
    this.playerReserve = 1,
    this.callTimeout = defaultCallTimeout,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// Safety limit for one gated call once it has a slot. The engine's own
  /// limit for a video list is 60s; this is a little longer so the engine
  /// normally answers first, and a stuck call can never hold a slot forever.
  static const Duration defaultCallTimeout = Duration(seconds: 70);

  /// See [defaultCallTimeout].
  final Duration callTimeout;

  final DateTime Function() _now;

  /// Last time a call had to queue for a slot, or was handed one after
  /// queueing. See [queuedSince].
  DateTime? _lastQueueAt;

  /// The gate the Windows Aniyomi providers share.
  static final AniyomiCallGate instance = AniyomiCallGate();

  /// True where the gate applies (Windows desktop).
  static bool get enabled =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  /// The calls worth gating: the heavy, per-episode ones a sweep makes.
  /// Browsing calls (search, popular, covers) are left alone.
  static bool gates(String method) =>
      method == 'getEpisodes' || method == 'getVideoList';

  /// Zone key under which [runWith] stores the current [AniyomiCallTicket].
  static const Object _ticketKey = #aniyomiCallTicket;

  /// Runs [body] so every gated call it makes (also after awaits) carries
  /// [ticket]. Calls made outside any ticket count as
  /// [AniyomiCallPriority.normal] and are never dropped.
  static R runWith<R>(AniyomiCallTicket ticket, R Function() body) =>
      runZoned(body, zoneValues: {_ticketKey: ticket});

  /// The ticket of the zone the caller runs in, if any.
  static AniyomiCallTicket? get currentTicket =>
      Zone.current[_ticketKey] as AniyomiCallTicket?;

  /// How many gated calls may run at the same time.
  final int maxParallel;

  int _running = 0;

  /// One extra slot only the player may use. A running download, the
  /// subtitle backfill or the show page's warm-up can hold both normal slots
  /// for up to [callTimeout]; without this the player's call could only jump
  /// the queue and still wait for one of them to finish before Play loads.
  final int playerReserve;

  /// Player calls running right now on the [playerReserve] slot.
  int _reserveRunning = 0;
  final List<_Waiter> _waiting = [];
  final Map<String, ({Future<String?> future, List<AniyomiCallTicket?> by})>
  _inFlight = {};

  /// Calls running right now (for tests).
  @visibleForTesting
  int get running => _running;

  /// Calls waiting for a free slot (for tests).
  @visibleForTesting
  int get waiting => _waiting.length;

  /// True when some call is queued right now, or queued (or left the queue)
  /// after [since]. Time spent in the queue is not the source's fault, so the
  /// playback resolver does not count a slow answer against an Aniyomi source
  /// while this is true.
  bool queuedSince(DateTime since) {
    if (_waiting.isNotEmpty) return true;
    final at = _lastQueueAt;
    return at != null && at.isAfter(since);
  }

  /// Runs [call] under the gate. [key] names the request (method plus its
  /// arguments); a second request with the same key while the first is still
  /// running gets the first one's result instead of a new call. The caller's
  /// [currentTicket] decides how urgent the call is; a joiner's ticket counts
  /// too, so the player joining a background call lifts it up the queue.
  Future<String?> run(String key, Future<String?> Function() call) {
    final ticket = currentTicket;
    final joined = _inFlight[key];
    if (joined != null) {
      joined.by.add(ticket);
      // Lets this joiner's cancel drop the call too, if it is still waiting.
      ticket?._listeners.add(_dropCancelled);
      return joined.future;
    }
    final by = <AniyomiCallTicket?>[ticket];
    final future = _limited(call, by);
    _inFlight[key] = (future: future, by: by);
    // Forget the entry once it settles. Errors are left for the callers;
    // this side listener only swallows its own copy.
    unawaited(
      future.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
        if (identical(_inFlight[key]?.future, future)) _inFlight.remove(key);
      }),
    );
    return future;
  }

  Future<String?> _limited(
    Future<String?> Function() call,
    List<AniyomiCallTicket?> by,
  ) async {
    var onReserve = false;
    if (_running >= maxParallel &&
        _reserveRunning < playerReserve &&
        _Waiter(by).priority == AniyomiCallPriority.player) {
      // Every normal slot is busy: the player takes its reserved one.
      _reserveRunning++;
      onReserve = true;
    } else if (_running >= maxParallel) {
      final waiter = _Waiter(by);
      _waiting.add(waiter);
      _lastQueueAt = _now();
      // A cancelled requester wakes the queue so its call can be dropped.
      for (final t in by) {
        t?._listeners.add(_dropCancelled);
      }
      // The slot is handed over by the call that finishes, still counted.
      // False means every requester went away while this call waited.
      final go = await waiter.turn.future;
      for (final t in by) {
        t?._listeners.remove(_dropCancelled);
      }
      if (!go) return null;
    } else {
      _running++;
    }
    try {
      // A stuck call gives its slot back after [callTimeout]; the caller
      // gets a TimeoutException (the provider turns that into "no answer").
      return await call().timeout(callTimeout);
    } finally {
      // The reserved slot is simply freed; queued calls keep waiting for a
      // normal slot (where the player is still served first).
      if (onReserve) {
        _reserveRunning--;
      } else {
        _handOff();
      }
    }
  }

  /// Gives the slot of a call that just finished to the most urgent waiting
  /// call, or frees it when nobody waits.
  void _handOff() {
    final next = _mostUrgent();
    if (next != null) {
      // Pass this slot straight to the next waiting call.
      _waiting.remove(next);
      _lastQueueAt = _now();
      next.turn.complete(true);
    } else {
      _running--;
    }
  }

  /// The waiting call with the highest priority, oldest first on a tie.
  _Waiter? _mostUrgent() {
    _Waiter? best;
    for (final w in _waiting) {
      if (best == null || w.priority.index > best.priority.index) best = w;
    }
    return best;
  }

  /// Answers null to every waiting call whose requesters all cancelled.
  void _dropCancelled() {
    for (final w in _waiting.where((w) => w.dropped).toList()) {
      _waiting.remove(w);
      w.turn.complete(false);
    }
  }
}

/// One gated call waiting for a slot, with every requester that asked for it.
class _Waiter {
  _Waiter(this.by);

  /// Who asked for this call (null is a caller with no ticket).
  final List<AniyomiCallTicket?> by;

  /// Completed with true when the call gets a slot, false when dropped.
  final Completer<bool> turn = Completer<bool>();

  /// The most urgent level among the requesters that are still there.
  AniyomiCallPriority get priority {
    var p = AniyomiCallPriority.background;
    for (final t in by) {
      if (t?.cancelled ?? false) continue;
      final level = t?.priority ?? AniyomiCallPriority.normal;
      if (level.index > p.index) p = level;
    }
    return p;
  }

  /// True when every requester cancelled (a caller without a ticket never
  /// does).
  bool get dropped => by.every((t) => t != null && t.cancelled);
}
