import 'dart:async';

import 'package:flutter/foundation.dart';

import '../provider/link_patience.dart';
import '../aniyomi/aniyomi_call_gate.dart';
import '../boot_network.dart';
import '../desktop/desktop_source_cf_cooldown.dart';
import '../models/episode.dart';
import '../models/video_source.dart';
import '../playback/source_health_store.dart';
import '../di/injector.dart';
import '../logging/lifecycle_label.dart';
import '../provider/cf_solve_needed.dart';
import '../provider/cloudstream_provider.dart';
import '../provider/js_call_scheduler.dart' show inProviderCaller;
import '../provider/js_engine.dart';
import '../provider/provider_manager.dart';
import '../repository/source_repository.dart';
import 'match_store.dart';
import 'source_matcher.dart';
import 'source_order_prefs.dart';
import 'source_reachability.dart';
import 'source_score_store.dart';
import 'zmode_ids.dart';
import 'zmode_source_prefs.dart';

/// Why one source did not end the sweep. Recorded for every candidate so a
/// failure can say what actually happened instead of "no source has this".
///
/// The distinction that matters to a viewer is whether a source ANSWERED.
/// [timedOut], [cloudflare], [unhealthy] and [cooldown] mean it never really
/// did — and telling someone an episode does not exist because four sources
/// were slow is simply untrue. [streamsDead] is a source that answered with
/// links that turned out not to play. The rest are real answers.
enum SweepReason {
  timedOut,
  cloudflare,
  unhealthy,
  cooldown,
  failed,
  streamsDead,
  noTitleMatch,
  episodeMissing,
  noStreams,
}

/// One candidate's verdict in a sweep.
typedef SweepOutcome = ({String sourceId, String name, SweepReason reason});

/// A short, true sentence about why a sweep found nothing, or null when the
/// outcomes say nothing the caller doesn't already know.
///
/// Only speaks up for the reasons that leave the question open — a source that
/// was never really asked, or one whose links turned out to be dead. If every
/// source genuinely answered and genuinely lacked the episode, the caller's
/// own message is already the right one.
String? sweepFailureDetail(List<SweepOutcome> outcomes) {
  String names(SweepReason r) {
    final n = outcomes.where((o) => o.reason == r).map((o) => o.name).toList();
    if (n.isEmpty) return '';
    if (n.length == 1) return n.first;
    if (n.length == 2) return '${n[0]} and ${n[1]}';
    return '${n.first} and ${n.length - 1} others';
  }

  final slow = names(SweepReason.timedOut);
  final deadLinks = names(SweepReason.streamsDead);
  final cf = names(SweepReason.cloudflare);
  final cooling = names(SweepReason.cooldown);
  final unwell = names(SweepReason.unhealthy);

  if (slow.isNotEmpty) return '$slow took too long to answer';
  if (deadLinks.isNotEmpty) return '$deadLinks gave links that would not open';
  if (cf.isNotEmpty) return '$cf needs a Cloudflare check';
  if (cooling.isNotEmpty) return '$cooling was skipped after a recent timeout';
  if (unwell.isNotEmpty) return '$unwell is not responding';
  return null;
}

/// Thrown when no installed source can play this metadata episode — either
/// because no source has the title, the episode is missing everywhere, or
/// every source that has it returned no streams.
class EpisodeNotAvailable implements Exception {
  const EpisodeNotAvailable(
    this.canonical,
    this.episode, {
    this.hadTitleMatch = false,
    this.outcomes = const [],
    this.selectedSourceName,
  });
  final ZCanonical canonical;
  final int episode;

  /// True when at least one source matched the show but none could serve this
  /// episode (missing or empty streams).
  final bool hadTitleMatch;

  /// What each candidate actually did. See [sweepFailureDetail].
  final List<SweepOutcome> outcomes;

  /// Set when a user-selected source alone was checked.
  final String? selectedSourceName;

  @override
  String toString() => hadTitleMatch
      ? 'Episode $episode is not available on any source for $canonical'
      : 'No installed source has $canonical';
}

/// Thrown when a sweep is abandoned because the viewer left playback.
///
/// Its own type on purpose. It is NOT a verdict about the episode: most of the
/// candidates were never asked, so it must not be recorded as a miss and must
/// not be shown to anyone — by the time it is thrown the screen that asked for
/// it is already gone.
class PlaybackAborted implements Exception {
  const PlaybackAborted();

  @override
  String toString() => 'Playback sweep abandoned — the viewer left';
}

/// Result of a successful play-time resolve for `zm://…/ep/n`.
class ResolvedPlayback {
  const ResolvedPlayback({
    required this.match,
    required this.episodeUrl,
    required this.streams,
    required this.show,
    required this.episode,
  });

  final SourceMatch match;
  final String episodeUrl;
  final List<VideoSource> streams;
  final ZCanonical show;
  final int episode;
}

/// One emission of [PlaybackResolver.resolveProgressive]: the winner so far
/// plus the streams known to date, in final-list order. `done == true` ends
/// the stream; no further events follow a done event.
class ProgressiveResolve {
  const ProgressiveResolve({
    required this.match,
    required this.episodeUrl,
    required this.streams,
    required this.done,
  });

  final SourceMatch match;
  final String episodeUrl;
  final List<VideoSource> streams;
  final bool done;
}

/// Sweeps installed video sources at play time until one can serve streams for
/// a metadata episode. Winner is cached for [polledSources] and next-episode
/// prefetch on the same session.
class PlaybackResolver {
  PlaybackResolver({
    required SourceMatcher matcher,
    required SourceRepository sources,
    required MatchStore store,
    required ZSourcePrefs prefs,
    required SourceHealthStore health,
    required List<({String id, String name})> Function(ZKind) candidates,

    /// Overridable so tests don't have to wait [defaultPerSourceBudget] out.
    Duration? perSourceBudget,

    /// Likewise for [chosenSourceBudget].
    Duration? chosenBudget,

    /// Likewise for [relaxedPerSourceBudget].
    Duration? relaxedBudget,

    /// Desktop companions resolve off the UI thread and may collect links for
    /// sixty seconds. Kept injectable for bounded transport regression tests.
    Duration? companionBudget,

    /// Windows: the shorter limit for a playback ("fast") ask of a CloudStream
    /// source, see [companionFastBudget]. Injectable for tests; when left out
    /// it follows [companionBudget] if a test set that, else 30 s.
    Duration? companionFastBudget,

    /// Counts a play against the source that served it. Optional — see
    /// [_scores].
    SourceScoreStore? scores,

    /// Windows: how much longer a sweep listens for sources that ran past
    /// their budget. Injectable so tests need not wait [slowSourceGrace].
    Duration? slowGrace,

    /// Windows: how long the top source of a wave is waited for before a
    /// lower source's ready links may play. Injectable so tests need not
    /// wait [desktopHeadStart].
    Duration? headStart,
  }) : _budget = perSourceBudget ?? defaultPerSourceBudget,
       _slowGrace = slowGrace ?? slowSourceGrace,
       _headStart = headStart ?? desktopHeadStart,
       _companionBudget =
           companionBudget ?? perSourceBudget ?? const Duration(seconds: 75),
       _companionFastBudget =
           companionFastBudget ??
           companionBudget ??
           perSourceBudget ??
           PlaybackResolver.companionFastBudget,
       _chosenBudget = chosenBudget ?? chosenSourceBudget,
       _relaxedBudget =
           relaxedBudget ?? perSourceBudget ?? relaxedPerSourceBudget,
       _matcher = matcher,
       _sources = sources,
       _store = store,
       _prefs = prefs,
       _health = health,
       _candidates = candidates,
       _scores = scores {
    // Windows: note network changes from the start, so a failure during a
    // drop is recognised even when it is the first slow try of the session.
    if (_patient) _watchNetwork();
  }

  final SourceMatcher _matcher;
  final SourceRepository _sources;
  final MatchStore _store;
  final ZSourcePrefs _prefs;
  final SourceHealthStore _health;
  final List<({String id, String name})> Function(ZKind) _candidates;

  /// Counts a play against the source that served it, so Auto Resolve can rank
  /// on what has actually worked. Optional: every existing test builds this
  /// resolver without one, and a missing store simply means nothing is counted.
  final SourceScoreStore? _scores;
  late Future<({String title, String? alt, int? malId})> Function(ZCanonical c)
  _titleLookup;

  /// Wired by [MetadataRepository] after construction to break the cycle.
  void bindTitleLookup(
    Future<({String title, String? alt, int? malId})> Function(ZCanonical c) fn,
  ) {
    _titleLookup = fn;
  }

  /// Cached winning source episode url per `zm://…/ep/n` for poll/prefetch.
  ///
  /// Keyed by url AND category: sub and dub are different episode lists for
  /// the same metadata url, so a single key would hand a dub request whatever
  /// sub resolved earlier — the same stale-cache shape that made a switched
  /// source keep playing the old one.
  ///
  /// The winning match is kept too, so [resolveProgressive] can replay it
  /// without re-sweeping.
  final Map<String, ({String episodeUrl, String sourceId, SourceMatch match})>
  _winners = {};

  /// An uninstall may happen after an episode won. Retire only this transient
  /// cache entry; saved matches, jobs, media files and progress remain intact.
  ({String episodeUrl, String sourceId, SourceMatch match})? _availableWinner(
    String key,
  ) {
    final winner = _winners[key];
    if (winner != null && !_sources.hasSource(winner.sourceId)) {
      _winners.remove(key);
      return null;
    }
    return winner;
  }

  static String _winKey(String zmEpisodeUrl, String category) =>
      '$zmEpisodeUrl|$category';

  /// In-flight resolves keyed by metadata episode url.
  final Map<String, ({String providers, Future<ResolvedPlayback> future})>
  _inFlight = {};

  /// How long one candidate may hold the sweep before we move on. Measured on
  /// a real device: a JS provider with its own 15s internal timeout took 15.8s
  /// and then 38s, an Aniyomi source sat 12.5s on a Cloudflare page, another
  /// 7.3s before an IOException — four sources turned a single Play tap into
  /// 100 seconds of frozen UI, because JS providers ran on the UI isolate and
  /// a second spent in one was a second of frames not drawn.
  ///
  /// That last part is no longer true where [JsEngine.runsOffUiIsolate] — the
  /// wait is now just a wait — so this 8s is now only the fallback for where
  /// it IS still true (Apple, which runs JavaScriptCore in-process). There,
  /// 8s of patience would still be 8s of frozen frames.
  ///
  /// Everywhere else, see [relaxedPerSourceBudget].
  static const Duration defaultPerSourceBudget = Duration(seconds: 8);
  final Duration _budget;
  final Duration _companionBudget;

  /// Windows (plan item C2): how long a playback ask of a CloudStream
  /// (`cs:`) source may hold a sweep. The engine now hands playback its first
  /// links as soon as they are found (first link plus 0.7 s, see
  /// `CloudStreamLinkSessions`), so waiting the full 75 s that covers the
  /// engine's 60 s collection only kept a stalled source holding up its wave.
  ///
  /// Only the fast (playback) ask is shortened. A full ask (downloads, the
  /// download dialog, fresh links) still needs every mirror and keeps
  /// [_companionBudget]. A source that runs past 30 s on a playback sweep is
  /// not dropped: Windows keeps listening for it for [slowSourceGrace] once
  /// the quicker sources came back empty, so a slow first link still plays.
  static const Duration companionFastBudget = Duration(seconds: 30);
  final Duration _companionFastBudget;

  /// What an un-chosen source gets where the wait costs no frames.
  ///
  /// 8s was never the source's fault. It bounded UI freeze, and once provider
  /// JS moved off the UI isolate it stopped bounding anything except total
  /// sweep length — while still being short enough to throw away a source that
  /// simply answers slowly. That produced the reported bug directly: a source
  /// needing ~12s was cut off by Auto Resolve and reported as having nothing,
  /// then played perfectly the moment the viewer picked it by hand, because a
  /// hand-picked source gets [chosenSourceBudget] instead.
  ///
  /// Same patience for both now, so "Auto Resolve says no, picking it says
  /// yes" cannot happen. Total sweep length is bounded by the source cap and
  /// the waves instead — by asking fewer sources and asking them together,
  /// rather than by giving up on each one early.
  /// How many candidates a sweep asks at once.
  ///
  /// Three, not ten: the sweep stops at the first source that answers, so a
  /// bigger wave spends requests on titles that were about to work anyway.
  /// Three roughly thirds the wait when nothing has the episode while asking
  /// at most two sources more than strictly needed when something does.
  ///
  /// Caveat worth knowing: the bundled JS providers share one QuickJS engine
  /// (`_serialized` in provider_manager.dart), so several of THOSE in one wave
  /// still run one after another. CloudStream, Aniyomi and Mihon sources are
  /// native and genuinely overlap, and they are the bulk of a real library.
  static const int sweepWaveSize = 3;

  static const Duration relaxedPerSourceBudget = Duration(seconds: 20);
  final Duration _relaxedBudget;

  /// What a source the viewer PICKED gets instead — pinned for this title, or
  /// set as the default for the kind. Both are an explicit "use this one", and
  /// cutting that off at 8s is what produced "nothing plays" on a source the
  /// viewer knew was fine, just slow.
  ///
  /// Only applied where provider JS runs off the UI isolate
  /// ([JsEngine.runsOffUiIsolate]). The 8s above was never about the source's
  /// patience — it bounded how long the UI could be frozen. Where that is
  /// still true, a 25s wait would still be 25 frozen seconds, so the tight
  /// budget stands.
  ///
  /// 25s, not 60s: on Windows a slow chosen source's late answer is still
  /// collected by [slowSourceGrace] ("answered after its budget"), so a 60s
  /// budget only made every wave with a slow or queued pinned source wait
  /// about a minute before playing.
  static const Duration chosenSourceBudget = Duration(seconds: 25);
  final Duration _chosenBudget;

  /// Windows: what an Aniyomi source ("ani:…") gets in the download search,
  /// instead of [relaxedPerSourceBudget] or [chosenSourceBudget].
  ///
  /// Only two Aniyomi calls run at once (see [AniyomiCallGate]), and the
  /// download search's clock starts when it asks, not when the gate hands
  /// the call a slot. Right after the show page or the player asked the same
  /// sources, the dialog's asks wait in that queue, and 20 s ran out before
  /// they had even started: "No source had this episode" while Anikoto was
  /// still answering. This is the gate's own limit for one call once it has
  /// a slot. One download ask can make two gated calls in a row (episode
  /// list, then video list), each of which may queue, so when the gate had
  /// calls queued during the ask the search gives it one more of these
  /// ([downloadAniyomiExtendIf]), within [downloadAniyomiWallClock].
  ///
  /// The source only holds a search worker for its usual budget
  /// ([downloadCandidates] sets freeWorkerAfter); after that the next
  /// source (a CloudStream one, say) is asked as before, and the Aniyomi
  /// answer is still taken if it comes. So other sources are not kept
  /// waiting, and no work is added: the call keeps running in the engine
  /// either way, the search just stops throwing its answer away.
  static const Duration downloadAniyomiBudget =
      AniyomiCallGate.defaultCallTimeout;

  /// Windows: how long the whole download search may run when it asks
  /// Aniyomi sources, instead of the search's usual 90 s. An Aniyomi source
  /// asked at the start may need two [downloadAniyomiBudget]s (140 s) when
  /// the gate was busy, and a CloudStream source asked after the first
  /// Aniyomi workers moved on (about 20 s in) needs its own 75 s. Cancelling
  /// the dialog still stops the search at once.
  static const Duration downloadAniyomiWallClock = Duration(seconds: 150);

  /// True when a download search for [sourceId] gets
  /// [downloadAniyomiBudget]: an Aniyomi source where the call gate applies
  /// (Windows).
  static bool usesDownloadAniyomiBudget(String sourceId) =>
      sourceId.startsWith('ani:') && AniyomiCallGate.enabled;

  /// For a download ask that ran out of [downloadAniyomiBudget]: true when
  /// the gate made calls queue since [askedAt], so part of that time was
  /// spent waiting for a slot, not on the source. Same test playback uses
  /// before counting a slow Aniyomi answer against the source.
  static bool downloadAniyomiExtendIf(DateTime askedAt) =>
      AniyomiCallGate.instance.queuedSince(askedAt);

  /// The budget for [sourceId] given the sources this viewer chose.
  ///
  /// Where the wait is free (JS off the UI isolate), a chosen source still gets
  /// the most patience, and everything else gets [relaxedPerSourceBudget]
  /// rather than the old 8s. Where it is not free, the tight budget applies to
  /// everything, chosen or not — exactly as before.
  ///
  /// [fast] says whether the ask is a playback one (first usable link) or a
  /// full one (every mirror). It only matters for CloudStream on Windows.
  Duration _budgetFor(
    String sourceId,
    Set<String> chosen, {
    bool fast = false,
  }) {
    // The desktop CS3 engine collects mirrors for up to 60s. Applying the
    // in-process QuickJS 8s limit discarded valid replies and poisoned the
    // provider's health before extraction had finished.
    if (sourceId.startsWith('cs:')) {
      // Windows (plan item C2): a playback ask returns on the first links,
      // so it gets the shorter limit.
      // This 30 s limit counts on the engine sending its first links early
      // (plan item C1, the shipped engine-core.jar). An older engine that
      // only answers once its full 60 s collection ends would overrun it on
      // every play and lean on the slow-source grace instead.
      if (fast && _patient) return _companionFastBudget;
      return _companionBudget;
    }
    if (_isNativeSource(sourceId) && !sourceId.startsWith('lnr:')) {
      return chosen.contains(sourceId) ? _chosenBudget : _relaxedBudget;
    }
    if (!JsEngine.runsOffUiIsolate) return _budget;
    return chosen.contains(sourceId) ? _chosenBudget : _relaxedBudget;
  }

  /// The sources the viewer explicitly picked for [c] — the per-title pin and
  /// the kind-wide default. NOT `lastPlayed`: that is the app's own memory of
  /// a successful Auto Resolve, not a choice anybody made.
  Set<String> _chosenSources(ZCanonical c) => {
    ?_matcher.pinnedSource(c),
    ?_prefs.get(c.kind),
  };

  /// Tighter than [_budget], because the two are asking different questions.
  /// Playback is worth waiting 8s for — it is the thing you asked for. A
  /// browse list is not: a source that cannot say whether it lists an episode
  /// within 5 seconds is not the one you are about to pick.
  static const Duration probeBudget = Duration(seconds: 5);

  /// Sources that blew [perSourceBudget], and when. Without this the very next
  /// automatic sweep (next episode, probe, Home re-ask) pays the same 38
  /// seconds again — which is exactly what the device log showed, twice in a
  /// row for the same source.
  ///
  /// Cleared by [invalidateWinner] / [invalidateShow] when the viewer
  /// explicitly asks to play (episode tap, Retry). The cooldown is only for
  /// background / follow-on work — a tap means "try again".
  ///
  /// Deliberately NOT [SourceHealthStore]: a timeout there is recorded as
  /// "alive but slow" on purpose, so a slow source keeps appearing in search
  /// results (see its `record`). This is a playback-only, session-only memory
  /// with its own short cooldown, so nothing about search changes.
  final Map<String, DateTime> _overBudget = {};
  static const Duration overBudgetCooldown = Duration(minutes: 10);

  /// Sources whose links were handed over and then would not play, per
  /// `zm://…|category`. A source can answer a sweep perfectly and still be
  /// useless: a dead CDN link resolves in two seconds and fails in the player.
  /// Without this the very next resolve hands back the same dead link, so the
  /// player had nowhere to go and said "every source failed" having asked
  /// exactly one.
  ///
  /// Episode-scoped and session-only. Cleared by [invalidateWinner], so an
  /// episode tap or Retry gives every source another chance.
  final Map<String, Set<String>> _unplayable = {};

  /// Records that [sourceId]'s links did not play for this episode, and drops
  /// it as the cached winner so the next resolve sweeps past it.
  ///
  /// Deliberately NOT [invalidateWinner]: that clears the very memory this is
  /// trying to write, and the next sweep would pick the same dead source.
  void markSourceUnplayable(
    String zmEpisodeUrl,
    String sourceId, {
    String category = 'sub',
  }) {
    final key = _winKey(zmEpisodeUrl, category);
    (_unplayable[key] ??= <String>{}).add(sourceId);
    _winners.remove(key);
    _noSource.remove(key);
    debugPrint(
      '[playback] markSourceUnplayable · $sourceId for $zmEpisodeUrl '
      '($category) — ${_unplayable[key]!.length} now excluded',
    );
  }

  /// How many sources have been tried and found unplayable for this episode.
  /// The player says so when it finally gives up.
  int unplayableCount(String zmEpisodeUrl, {String category = 'sub'}) =>
      _unplayable[_winKey(zmEpisodeUrl, category)]?.length ?? 0;

  /// Bumped by [abortSweeps]. A sweep captures this before its loop and stops
  /// as soon as it no longer matches.
  int _sweepGen = 0;

  /// Stop the playback sweeps that are running right now, at their next
  /// candidate. Called when the viewer leaves the player.
  ///
  /// A sweep walks every installed source at up to [defaultPerSourceBudget]
  /// each, and nothing used to end it early. `.timeout` only stops WAITING:
  /// the JS call underneath keeps the single provider queue — and with it the
  /// UI isolate — busy until its own 15s limit. So backing out while the sweep
  /// was still going left every remaining candidate queueing up behind a
  /// screen nobody could touch, which is what "the app froze" was.
  ///
  /// The candidate already in flight cannot be called back; it finishes either
  /// way. This stops the ones after it, which is where the time went.
  ///
  /// Playback sweeps only. A filtered sweep (downloading) is nobody's
  /// foreground wait — closing the player must not cancel a download.
  void abortSweeps() {
    _sweepGen++;
    // Moving the generation only stops the NEXT candidate — the loop reads it
    // between candidates. The one already in flight was still waited out, up
    // to its whole budget, and at the 25s a chosen source gets that reads as a
    // frozen app. Waking the sweep is what makes leaving immediate.
    if (!_abortSignal.isCompleted) _abortSignal.complete();
    // Fresh signal, so a sweep started after this one isn't born aborted.
    _abortSignal = Completer<void>();
    // The native hunt behind the in-flight candidate is uncancellable from
    // here by waiting — tell it to stop so dead servers stop holding a pool
    // thread to their cap after the screen is gone.
    unawaited(CloudStreamProvider.cancelInFlightLinks());
  }

  /// Completed by [abortSweeps] to wake a sweep blocked on a candidate.
  /// Rotated there, so each abort only wakes the sweeps that were running.
  Completer<void> _abortSignal = Completer<void>();

  /// Sweeps that ended with nothing able to serve the episode, and when.
  ///
  /// The catalogue routinely lists more episodes than any source has — an
  /// airing show's announced count, a season pack a source hasn't finished —
  /// so the LAST episode of a title is often one nobody can play. Rediscovering
  /// that cost a real episode-list fetch against EVERY candidate, ~25s of
  /// frozen UI, and it ran again the moment Home re-asked after you backed out
  /// of the player. The answer doesn't change minute to minute; remember it.
  ///
  /// Short-lived and cleared by [invalidateWinner], so installing a source,
  /// solving a Cloudflare challenge or hitting Retry all get a fresh sweep.
  final Map<String, ({DateTime at, bool hadTitleMatch, String providers})>
  _noSource = {};
  static const Duration noSourceCooldown = Duration(minutes: 5);

  /// A miss only describes the provider inventory that was actually swept.
  /// Adding a working plugin must not inherit another inventory's five-minute miss.
  String _providerSignature(String episodeUrl) {
    final parsed = ZmodeIds.parseEpisode(episodeUrl);
    if (parsed == null) return '';
    final ids = _candidates(
      parsed.show.kind,
    ).map((s) => s.id).where(_sources.hasSource).toSet().toList()..sort();
    return ids.join('\u0000');
  }

  ({DateTime at, bool hadTitleMatch, String providers})? _currentMiss(
    String url,
    String category,
  ) {
    final key = _winKey(url, category);
    final miss = _noSource[key];
    if (miss != null && miss.providers != _providerSignature(url)) {
      _noSource.remove(key);
      return null;
    }
    return miss;
  }

  /// Late provider replies belong to the inventory that started the request.
  /// Retire the reply without mutating a newer lookup or its winning source.
  void _checkProviderInventory(String url, String providers) {
    if (_providerSignature(url) != providers) throw const PlaybackAborted();
  }

  bool _recentlyOverBudget(String id) {
    final at = _overBudget[id];
    if (at == null) return false;
    if (DateTime.now().difference(at) < overBudgetCooldown) return true;
    _overBudget.remove(id);
    return false;
  }

  // ── Windows: patient sweeps ───────────────────────────────────────────────
  //
  // On Windows the Aniyomi and CloudStream sources run in a companion engine
  // and are often slow rather than broken: a reply after 25-40s is normal.
  // Cutting them off at their budget and calling the episode unavailable made
  // "video doesn't play" while the answer was still on its way, and one slow
  // try put the source on the 10 minute skip list. On Windows a sweep now
  // keeps listening for sources that ran past their budget, and only repeated
  // real failures (never ones during a network change) skip a source.

  /// True on Windows desktop; phone, TV and web keep the old rules.
  static bool get _patient =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  /// How much longer a Windows sweep waits for sources that ran past their
  /// budget once every quicker source came back empty.
  ///
  /// 30s (was 45s): with a 20-25s budget in front of it this still gives a
  /// slow source close to a minute in all, while a sweep where nothing has
  /// the episode stops keeping the viewer waiting so long. CloudStream's
  /// playback budget is 30s too ([companionFastBudget]); a full ask keeps
  /// [_companionBudget] (75s), so its 60s link collection is still waited out.
  static const Duration slowSourceGrace = Duration(seconds: 30);
  final Duration _slowGrace;

  /// Windows: how long a playback sweep keeps to strict priority order inside
  /// a wave. Links are otherwise released top source first, so a lower
  /// source's links that were ready in two seconds sat waiting out the top
  /// source's 20-30 s budget (plus the slow-source grace). After this head
  /// start, the first source with playable links plays and the higher ones
  /// that answer later only add their links to the Sources list.
  static const Duration desktopHeadStart = Duration(seconds: 4);
  final Duration _headStart;

  // ── Windows: show page warm-up the player can join ───────────────────────

  /// Windows: hidden warm-ups started by the show page, per [_winKey].
  /// See [prefetchMatched].
  final Map<String, _Warmup> _warmups = {};

  /// How long a finished warm-up may still be joined by Play.
  static const Duration warmupLife = Duration(minutes: 2);

  /// Windows: asks ONLY [sourceId] (the source the show page matched) for
  /// [zmEpisodeUrl] in the background, so a Play press soon after can take
  /// over that work instead of starting the same search again.
  ///
  /// The old warm-up asked the shared catalogue, which on a timeout fell back
  /// to a full Auto Resolve sweep of every installed source; Play then ran a
  /// sweep of its own, and none of them shared work. This one never sweeps,
  /// its Aniyomi calls queue behind the player's ([AniyomiCallPriority]),
  /// and [cancelPrefetch] drops it when the show page closes. Nothing is
  /// remembered from it (winner, last played, score) unless Play joins it.
  Future<void> prefetchMatched(
    String zmEpisodeUrl,
    String sourceId, {
    String category = 'sub',
  }) async {
    final p = ZmodeIds.parseEpisode(zmEpisodeUrl);
    if (p == null || !_sources.hasSource(sourceId)) return;
    final key = _winKey(zmEpisodeUrl, category);
    if (_availableWinner(key) != null) return;
    final miss = _currentMiss(zmEpisodeUrl, category);
    if (miss != null && DateTime.now().difference(miss.at) < noSourceCooldown) {
      return;
    }
    final existing = _warmups[key];
    if (existing != null && existing.sourceId == sourceId && existing.fresh) {
      return;
    }
    if (_skipForCloudflare(sourceId) ||
        _health.isSkippable(sourceId) ||
        _recentlyOverBudget(sourceId)) {
      return;
    }
    existing?.ticket.cancel();
    final w = _Warmup(sourceId, AniyomiCallTicket(AniyomiCallPriority.background));
    _warmups[key] = w;
    final providers = _providerSignature(zmEpisodeUrl);
    debugPrint('[playback] warm-up · $sourceId for $zmEpisodeUrl ($category)');
    Future<_Attempt?> body() async {
      final t = await _titleLookup(p.show);
      if (w.ticket.cancelled) return null;
      return _tryCandidate(
        p,
        sourceId,
        t,
        fast: true,
        category: category,
        onTitleMatch: w.noteTitleMatch,
        onMiss: w.noteMiss,
      );
    }

    final cfBefore = CfSolveNeeded.sourceRevision(sourceId);
    // Deliberately NOT ProviderManager.inBackground: the JS lane is read when
    // each call is queued, so once Play joined this warm-up every later JS
    // call of it would still sit in the background lane (1 slot in 4, 25 s
    // queue ceiling) behind the joined sweep's own calls. One source's few
    // calls go in the normal lane; Aniyomi calls are ranked by the ticket.
    // Queued JS calls are dropped once the ticket is cancelled (page closed
    // before Play joined, or the joined sweep was left).
    final raw = AniyomiCallGate.runWith(
      w.ticket,
      () => inProviderCaller(
        () => _passively(body),
        () => !w.ticket.cancelled,
      ),
    );
    _trackCloudflare(sourceId, cfBefore, raw, (a) => a != null);
    // An answer that belongs to another source inventory is no answer.
    w.request = raw.then<_Attempt?>((a) {
      if (w.ticket.cancelled && !w.joined) return null;
      if (a != null && _providerSignature(zmEpisodeUrl) != providers) {
        return null;
      }
      return a;
    });
    // Never throws: a failed warm-up is simply no warm-up.
    w.raw = w.request.catchError((Object e) {
      debugPrint('[playback] warm-up · $sourceId failed: $e');
      w.failed = true;
      return null;
    });
    await w.raw;
  }

  /// Windows: the show page closed. Drops the warm-up for [zmEpisodeUrl]
  /// (every category) unless Play already joined it: its Aniyomi calls still
  /// waiting for a gate slot and its JS calls still queued for the engine are
  /// not sent, and its answer is not kept.
  void cancelPrefetch(String zmEpisodeUrl) {
    bool mine(String k) => k.startsWith('$zmEpisodeUrl|');
    for (final k in _warmups.keys.where(mine).toList()) {
      final w = _warmups[k]!;
      if (w.joined) continue;
      w.ticket.cancel();
      _warmups.remove(k);
      debugPrint('[playback] warm-up · ${w.sourceId} cancelled (page closed)');
    }
  }

  /// Windows: the warm-up a sweep may take over for [sourceId] under [key],
  /// or null. A taken warm-up is promoted to the player's priority and is no
  /// longer cancelled by the show page closing; from then on it belongs to
  /// the joining sweep, so its calls still queued (Aniyomi gate and JS
  /// engine) are dropped when that sweep's [abort] fires (the viewer left
  /// the player, or the sweep was replaced). Its answer, if one comes, is
  /// still handed to the joined sweep.
  _Warmup? _joinWarmup(String key, String sourceId, Future<Object?> abort) {
    if (!_patient) return null;
    final w = _warmups[key];
    if (w == null || w.sourceId != sourceId || w.ticket.cancelled) return null;
    if (!w.fresh || w.failed) {
      _warmups.remove(key);
      return null;
    }
    // Taken once: a later sweep (failover, Retry) asks the source afresh.
    _warmups.remove(key);
    w.joined = true;
    w.ticket.promote(AniyomiCallPriority.player);
    unawaited(abort.then<void>((_) => w.ticket.cancel()));
    debugPrint('[playback] Play joins the warm-up of $sourceId');
    return w;
  }

  /// Windows: whether [sourceId] should be held back for now because it is a
  /// second copy (another ecosystem, same name) of a source already asked in
  /// this pass, e.g. AniKoto installed both as a Zangetsu JS provider and as
  /// an Aniyomi extension. Asking the same site twice at once only doubles
  /// the wait.
  ///
  /// Held back only while the first copy is still running or after it
  /// answered with links. Once the first copy missed (no title match, no
  /// episode, failed, timed out) the copy is asked: the two
  /// ecosystems often search and match titles differently. A copy held back
  /// whose first copy misses later is asked by [_SitePass.withRetry] before
  /// the pass reports no source. Returns false (ask it) otherwise, and
  /// records the source as asked.
  bool _duplicateSite(String sourceId, _SitePass pass) {
    if (!_patient) return false;
    final site = _sources
        .displayName(sourceId)
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]'), '');
    if (site.isEmpty) return pass.launch(sourceId);
    final first = pass.firstBySite[site];
    if (first == null) {
      pass.firstBySite[site] = sourceId;
      return pass.launch(sourceId);
    }
    if (first == sourceId ||
        SourceRepository.ecosystemTag(first) ==
            SourceRepository.ecosystemTag(sourceId) ||
        pass.answered[first] == false) {
      return pass.launch(sourceId);
    }
    pass.held[sourceId] = first;
    return true;
  }

  /// Windows: a player-priority ticket for one playback sweep (see
  /// [AniyomiCallGate]), cancelled when [abort] fires so the sweep's calls
  /// still queued are not sent after the viewer left. Null elsewhere.
  AniyomiCallTicket? _playerTicket(Future<Object?> abort) {
    if (!_patient) return null;
    final ticket = AniyomiCallTicket(AniyomiCallPriority.player);
    unawaited(abort.then<void>((_) => ticket.cancel()));
    return ticket;
  }

  /// Runs [body] under [ticket] when there is one, else as it is.
  Future<T> _asPlayer<T>(
    AniyomiCallTicket? ticket,
    Future<T> Function() body,
  ) => ticket == null ? body() : AniyomiCallGate.runWith(ticket, body);

  /// The answers of one wave of [asks] (which never throw), in candidate
  /// order.
  ///
  /// Without [headStart] this is every answer, as before. With it (Windows
  /// playback), strict order holds only for [_headStart]: after that the wave
  /// returns as soon as any candidate has a hit, with the candidates that have
  /// not answered yet left null, so a ready lower source no longer waits out
  /// a slow top source's whole budget.
  Future<List<_Attempt?>> _waveAnswers(
    List<Future<_Attempt?>> asks, {
    required bool headStart,
  }) async {
    if (!headStart) return Future.wait(asks);
    final n = asks.length;
    final verdicts = List<_Attempt?>.filled(n, null);
    final landed = List<bool>.filled(n, false);
    final over = Completer<void>();
    final timer = Timer(_headStart, over.complete);
    var released = false;
    try {
      while (true) {
        // Strict order: the first hit whose higher candidates all answered.
        for (var i = 0; i < n && landed[i]; i++) {
          if (verdicts[i] != null) return verdicts;
        }
        if (released && verdicts.any((v) => v != null)) return verdicts;
        if (landed.every((l) => l)) return verdicts;
        final ev = await Future.any([
          for (var i = 0; i < n; i++)
            if (!landed[i])
              asks[i].then<({int i, _Attempt? a})>((a) => (i: i, a: a)),
          if (!released)
            over.future.then<({int i, _Attempt? a})>((_) => (i: -1, a: null)),
        ]);
        if (ev.i < 0) {
          released = true;
        } else {
          landed[ev.i] = true;
          verdicts[ev.i] = ev.a;
        }
      }
    } finally {
      timer.cancel();
    }
  }

  /// The time limit a sweep gives [sourceId] for a [fast] (playback) or full
  /// ask, for tests of plan item C2.
  @visibleForTesting
  Duration debugBudgetFor(String sourceId, {required bool fast}) =>
      _budgetFor(sourceId, const <String>{}, fast: fast);

  // ── Windows: Cloudflare skip for JS sources ───────────────────────────────

  /// Windows: which JS sources just missed behind a fresh Cloudflare
  /// challenge, and until when they are skipped. See
  /// [DesktopSourceCfCooldown]. Session-only, like the flag it replaces for
  /// the sweeps.
  final DesktopSourceCfCooldown _cfCooldown = DesktopSourceCfCooldown();

  /// The single "skip for Cloudflare?" check used by every call site:
  /// [resolveProgressive], [_resolve], [downloadCandidates] and [probeEach].
  /// Phone/TV and native sources read [CfSolveNeeded.sourceFlagged] exactly
  /// as before; JS sources on Windows use the short cooldown instead.
  bool _skipForCloudflare(String sourceId) => desktopSkipForCloudflare(
    sourceId,
    windows: _patient,
    cooldown: _cfCooldown,
  );

  /// Windows, JS sources only: when [outcome] (true = the ask found what it
  /// looked for) settles, records whether this ask missed while the source
  /// reported a NEW challenge (its [CfSolveNeeded.sourceRevision] moved
  /// since [revisionBefore]). That is the only thing that starts the
  /// cooldown; a hit ends it. Listens to the request itself, not its budget,
  /// so a slow answer that lands after the budget still counts.
  ///
  /// Takes the raw request and a [hit] test (not an already-derived future)
  /// on purpose: a derived future made before the platform check would, off
  /// Windows, carry the request's error with no listener and surface it as
  /// an unhandled error. Only the Windows path listens at all.
  void _trackCloudflare<T>(
    String sourceId,
    int revisionBefore,
    Future<T> request,
    bool Function(T result) hit,
  ) {
    if (!_patient || !DesktopSourceCfCooldown.isJsSource(sourceId)) return;
    void rec(bool wasHit) => _cfCooldown.record(
      sourceId,
      hit: wasHit,
      revisionBefore: revisionBefore,
      revisionAfter: CfSolveNeeded.sourceRevision(sourceId),
    );
    unawaited(
      request.then<void>((r) => rec(hit(r)), onError: (Object _) => rec(false)),
    );
  }

  /// Windows, JS sources only: the reason to report for a miss of
  /// [sourceId]'s own ask. When the source recorded a NEW Cloudflare
  /// challenge during that ask (its revision moved since [revisionBefore]),
  /// the miss is reported as [SweepReason.cloudflare] so the dead-end dialog
  /// can offer Verify straight away, not only on the next sweep's skip.
  /// Everywhere else [reason] is returned unchanged.
  SweepReason _cfMissReason(
    String sourceId,
    int revisionBefore,
    SweepReason reason,
  ) {
    if (!_patient || !DesktopSourceCfCooldown.isJsSource(sourceId)) {
      return reason;
    }
    return CfSolveNeeded.sourceRevision(sourceId) != revisionBefore
        ? SweepReason.cloudflare
        : reason;
  }

  /// Failures in a row (no answer at all, or an error after the budget)
  /// before a Windows source goes on the [overBudgetCooldown] list.
  static const int overBudgetStrikes = 2;

  /// Windows: failures in a row per source, see [overBudgetStrikes].
  final Map<String, int> _slowStrikes = {};

  /// Last time the app went offline or came back online (Windows watch).
  static DateTime? _networkChangedAt;
  static VoidCallback? _networkListener;

  /// Starts noting network changes once, so a failure that happened while
  /// the connection was dropping or coming back is not held against a source.
  static void _watchNetwork() {
    if (_networkListener != null) return;
    final listener = _networkListener = () {
      _networkChangedAt = DateTime.now();
    };
    BootConnectivity.instance.offline.addListener(listener);
  }

  /// Forgets the network watch between tests.
  @visibleForTesting
  static void debugResetNetworkWatch() {
    final listener = _networkListener;
    if (listener != null) {
      BootConnectivity.instance.offline.removeListener(listener);
    }
    _networkListener = null;
    _networkChangedAt = null;
  }

  /// True when the network is down now, or went down or came back since a
  /// little before [since]. Failures in that window say nothing about the
  /// source.
  bool _networkFlapped(DateTime since) {
    if (BootConnectivity.instance.offline.value) return true;
    final at = _networkChangedAt;
    return at != null &&
        at.isAfter(since.subtract(const Duration(seconds: 30)));
  }

  /// Windows: a source ran past its budget. Keeps listening to [late] (the
  /// request underneath, still running) to decide whether that counts
  /// against it: an answer clears its record, an error or no answer within
  /// [_slowGrace] is one strike, and [overBudgetStrikes] strikes in a row
  /// put it on the skip list.
  void _watchSlowSource(
    String sourceId,
    Future<Object?> pending,
    DateTime started,
  ) {
    _watchNetwork();
    unawaited(
      pending.timeout(_slowGrace).then<void>((_) {
        // It answered, just slowly: slow is not broken.
        _slowStrikes.remove(sourceId);
      }, onError: (Object e) => _strike(sourceId, started)),
    );
  }

  /// Windows: true for an Aniyomi source ("ani:…") when some Aniyomi call
  /// had to queue for a slot since [started]. Its budget ran while it may
  /// have been waiting its turn, so the slowness may not be its own.
  bool _waitedInAniyomiGate(String sourceId, DateTime started) =>
      sourceId.startsWith('ani:') &&
      AniyomiCallGate.enabled &&
      AniyomiCallGate.instance.queuedSince(started);

  /// One failure for [sourceId]. Skipped when the network changed meanwhile,
  /// or (Aniyomi) when its call may have spent the time queued in the gate.
  void _strike(String sourceId, DateTime started) {
    if (_networkFlapped(started)) {
      debugPrint(
        '[playback] $sourceId failed while the network changed — '
        'not counted against it',
      );
      return;
    }
    if (_waitedInAniyomiGate(sourceId, started)) {
      debugPrint(
        '[playback] $sourceId was slow while Aniyomi calls were queued — '
        'not counted against it',
      );
      return;
    }
    final n = (_slowStrikes[sourceId] ?? 0) + 1;
    if (n >= overBudgetStrikes) {
      _slowStrikes.remove(sourceId);
      _overBudget[sourceId] = DateTime.now();
      debugPrint(
        '[playback] $sourceId failed $n times in a row — skipping it for '
        '${overBudgetCooldown.inMinutes}m',
      );
      return;
    }
    _slowStrikes[sourceId] = n;
    debugPrint(
      '[playback] $sourceId slow attempt failed ($n of $overBudgetStrikes '
      'before it is skipped)',
    );
  }

  /// A source ran past its budget. Windows: listen on (see
  /// [_watchSlowSource]). Elsewhere: straight onto the skip list, as before.
  void _overBudgetHit(
    String sourceId,
    Future<Object?> pending,
    DateTime started,
  ) {
    if (_patient) {
      _watchSlowSource(sourceId, pending, started);
    } else {
      _overBudget[sourceId] = DateTime.now();
    }
  }

  /// Windows: once every quick source came back empty, waits up to
  /// [_slowGrace] for the first of [slow] (sources past their budget whose
  /// requests are still running) to answer. Null when none does, or when
  /// [abort] fires because the viewer left. The player's loading screen keeps
  /// showing its progress meanwhile.
  Future<_Attempt?> _awaitSlowSources(
    String where,
    Map<String, Future<_Attempt?>> slow,
    Future<_Attempt?> abort,
  ) async {
    if (slow.isEmpty) return null;
    debugPrint(
      '[playback] $where · quick sources found nothing — still waiting up to '
      '${_slowGrace.inSeconds}s for ${slow.keys.join(", ")}',
    );
    final first = Completer<_Attempt?>();
    var left = slow.length;
    void settled() {
      if (--left == 0 && !first.isCompleted) first.complete(null);
    }

    for (final entry in slow.entries) {
      unawaited(
        entry.value.then<void>((a) {
          if (a != null && !first.isCompleted) {
            debugPrint(
              '[playback] $where · ${entry.key} answered after its budget',
            );
            first.complete(a);
          }
          settled();
        }, onError: (Object _) => settled()),
      );
    }
    // Give up after the grace, or as soon as the viewer leaves. Completing
    // [first] here also stops a later straggler from being taken (or logged)
    // after the sweep has already moved on.
    final giveUp = Timer(_slowGrace, () {
      if (!first.isCompleted) first.complete(null);
    });
    unawaited(
      abort.then<void>((_) {
        if (!first.isCompleted) first.complete(null);
      }),
    );
    try {
      return await first.future;
    } finally {
      giveUp.cancel();
    }
  }

  /// Resolves [zmEpisodeUrl] to playable streams, trying sources in priority
  /// order until one succeeds.
  Future<ResolvedPlayback> resolveForPlayback(
    String zmEpisodeUrl, {
    bool fast = false,
    String category = 'sub',
    bool Function(List<VideoSource> streams)? accept,
  }) {
    // A filtered sweep asks a narrower question; it must neither be answered
    // by, nor become, the shared in-flight future.
    // In-flight dedupe is per category too — a dub request must not be
    // answered by a sub resolve already running for the same url.
    final flightKey = _winKey(zmEpisodeUrl, category);
    if (accept == null) {
      final running = _inFlight[flightKey];
      if (running != null &&
          running.providers == _providerSignature(zmEpisodeUrl)) {
        return running.future;
      }
    }
    final miss = _currentMiss(zmEpisodeUrl, category);
    if (miss != null) {
      if (DateTime.now().difference(miss.at) < noSourceCooldown) {
        debugPrint(
          '[playback] resolveForPlayback · $zmEpisodeUrl → no source '
          '(remembered, skipping the sweep)',
        );
        final p = ZmodeIds.parseEpisode(zmEpisodeUrl);
        return Future.error(
          p == null || !miss.hadTitleMatch
              ? NoSourceMatch(p?.show ?? const ZCanonical(ZKind.anime, ''))
              : EpisodeNotAvailable(p.show, p.episode, hadTitleMatch: true),
        );
      }
      _noSource.remove(flightKey);
    }
    if (accept != null) {
      return _resolve(
        zmEpisodeUrl,
        fast: fast,
        category: category,
        accept: accept,
      );
    }
    final providers = _providerSignature(zmEpisodeUrl);
    late final Future<ResolvedPlayback> f;
    f = _resolve(zmEpisodeUrl, fast: fast, category: category).whenComplete(() {
      // A retired request must not erase the replacement's dedupe entry.
      if (identical(_inFlight[flightKey]?.future, f)) _inFlight.remove(flightKey);
    });
    _inFlight[flightKey] = (providers: providers, future: f);
    return f;
  }

  /// Progressive twin of [resolveForPlayback]: yields the first genuine hit
  /// without awaiting the rest of the sweep, then keeps yielding late
  /// arrivals until every wave settles or the viewer leaves.
  ///
  /// With Auto Resolve active, uses the same budgets, skip memory
  /// ([_overBudget]) and abort machinery as [_resolve]. An explicitly selected
  /// source is resolved alone; its later mirrors are collected by polling.
  /// The last successful source is also tried alone; failure starts the sweep.
  /// Download callers must keep using [resolveForPlayback]: a file needs every
  /// mirror upfront.
  ///
  /// Ordering is candidate order, exactly as [_resolve] reads its waves back:
  /// a wave's candidates are asked at once, but a hit is yielded only once
  /// every higher-priority candidate in its wave has answered. The pinned
  /// source is asked before its wave-mates are even started, so a fast
  /// non-pinned hit can never slip out ahead of a slow pinned miss — and a
  /// pinned miss means they are never asked at all.
  ///
  /// When a winner is already cached, the first event carries its streams
  /// immediately (same short-circuit as [sources]) and the stream ends — the
  /// poll path still collects the rest, exactly as on a replay today.
  Stream<ProgressiveResolve> resolveProgressive(
    String zmEpisodeUrl, {
    String category = 'sub',
    bool stopAfterFirstWave = false,
  }) async* {
    // Read FIRST, before any await — same reason as [_resolve]: a generation
    // taken after one reads whatever an abort already set, so the sweep it
    // was meant to stop never sees a change.
    final gen = _sweepGen;
    // Derived ONCE per sweep, not per candidate — same reason as [_resolve].
    final abortFuture = _abortSignal.future.then<_Attempt?>((_) => null);
    final p = ZmodeIds.parseEpisode(zmEpisodeUrl);
    if (p == null) {
      throw ArgumentError('not a metadata episode url: $zmEpisodeUrl');
    }
    // A sweep that found nothing is remembered by the full path; a replay
    // through here answers from that memory instead of paying the sweep again.
    final providerSignature = _providerSignature(zmEpisodeUrl);
    final flightKey = _winKey(zmEpisodeUrl, category);
    final miss = _currentMiss(zmEpisodeUrl, category);
    if (miss != null) {
      if (DateTime.now().difference(miss.at) < noSourceCooldown) {
        if (!miss.hadTitleMatch) throw NoSourceMatch(p.show);
        throw EpisodeNotAvailable(p.show, p.episode, hadTitleMatch: true);
      }
      _noSource.remove(flightKey);
    }
    // Winner-cache short-circuit, same as [sources]: a replay opens on the
    // cached winner's streams immediately instead of re-sweeping. `fast: true`
    // is what Play passes on that path today (prefetch/TTL/first-link).
    final hit = _availableWinner(flightKey);
    if (hit != null) {
      // A cached winner is resolved on the foreground Play path. Race the
      // provider call with the sweep abort so leaving the player does not
      // wait for a slow native/network lookup to return.
      final streams = await Future.any<List<VideoSource>>([
        _sources.sources(hit.episodeUrl, sourceId: hit.sourceId, fast: true),
        abortFuture.then<List<VideoSource>>(
          (_) => throw const PlaybackAborted(),
        ),
      ]);
      if (gen != _sweepGen) throw const PlaybackAborted();
      _checkProviderInventory(zmEpisodeUrl, providerSignature);
      if (streams.isNotEmpty) {
        yield ProgressiveResolve(
          match: hit.match,
          episodeUrl: hit.episodeUrl,
          streams: streams,
          done: true,
        );
        return;
      }
      // Stale winner: serves nothing anymore. Drop it and sweep fresh rather
      // than handing playback an empty list.
      _winners.remove(flightKey);
    }
    final t = await _titleLookup(p.show);
    // Explicit per-title and kind-wide choices both mean use this source, not
    // merely put it first in an Auto Resolve sweep.
    final selectedSource = _matcher.sourceForTitle(p.show);
    final ordered = _orderedCandidates(p.show);
    if (ordered.isEmpty) {
      throw NoSourceMatch(p.show);
    }

    final chosen = _chosenSources(p.show);
    final dead =
        _unplayable[_winKey(zmEpisodeUrl, category)] ?? const <String>{};
    final outcomes = <SweepOutcome>[];
    void note(String sourceId, SweepReason reason) => outcomes.add((
      sourceId: sourceId,
      name: _sources.displayName(sourceId),
      reason: reason,
    ));

    var hadTitleMatch = false;

    // Windows: sources past their budget whose requests are still running,
    // waited on once every wave came back empty (see [_awaitSlowSources]).
    final slow = <String, Future<_Attempt?>>{};

    // Windows: this sweep's Aniyomi calls jump ahead of background ones, and
    // the ones still queued are dropped when the viewer leaves.
    final ticket = _playerTicket(abortFuture);

    // Windows: sites already asked in this pass, see [_duplicateSite]. A copy
    // held back whose first copy missed is asked in one last wave.
    final sites = _SitePass();

    // One candidate, start to finish — same body as [_resolve]'s `ask`, minus
    // the download branch: progressive is always the foreground wait.
    Future<_Attempt?> ask(String sourceId) async {
      _Attempt? attempt;
      // Always a playback ("fast") ask here, see the call below.
      final budget = _budgetFor(sourceId, chosen, fast: true);
      final started = DateTime.now();
      // Windows: read before the ask so a challenge raised DURING it shows.
      final cfBefore = CfSolveNeeded.sourceRevision(sourceId);
      // Windows: the show page may already be asking this very source for
      // this episode. Take that request over instead of starting again; it
      // gets this ask's full budget from now on.
      final warm = _joinWarmup(flightKey, sourceId, abortFuture);
      // The request itself, kept apart from its budget so Windows can keep
      // listening after the budget runs out.
      final Future<_Attempt?> raw;
      if (warm != null) {
        warm.attach(
          onTitleMatch: () => hadTitleMatch = true,
          onMiss: (reason) =>
              note(sourceId, _cfMissReason(sourceId, cfBefore, reason)),
        );
        raw = warm.request;
      } else {
        raw = runZoned(
          () => _asPlayer(
            ticket,
            () => _tryCandidate(
              p,
              sourceId,
              t,
              // Playback needs the first usable link, not every mirror.
              // CloudStream can return early while its native link session
              // keeps resolving; the player picks up those later links
              // through pollSources.
              fast: true,
              category: category,
              onTitleMatch: () => hadTitleMatch = true,
              onMiss: (reason) =>
                  note(sourceId, _cfMissReason(sourceId, cfBefore, reason)),
            ),
          ),
          zoneValues: {patientLinksKey: chosen.contains(sourceId)},
        );
        _trackCloudflare(sourceId, cfBefore, raw, (a) => a != null);
      }
      try {
        final call = raw.timeout(budget);
        // Stop WAITING when the viewer leaves; the answer underneath is
        // dropped, exactly as for an over-budget candidate.
        attempt = await Future.any<_Attempt?>([call, abortFuture]);
        // The loser still completes. Swallow it, or the TimeoutException
        // nobody is waiting for surfaces as an unhandled async error.
        if (attempt == null) {
          unawaited(call.then<void>((_) {}, onError: (_) {}));
        }
        if (attempt != null) {
          _slowStrikes.remove(sourceId);
          // Windows: it answered with links, so its site is reachable.
          if (SourceMatcher.preferredIsTryFirst) {
            _matcher.reachability.markReachable(sourceId);
          }
        }
      } on TimeoutException {
        _overBudgetHit(sourceId, raw, started);
        if (_patient) slow[sourceId] = raw;
        note(sourceId, SweepReason.timedOut);
      } catch (e) {
        // Windows: an ask that threw right after a fresh Cloudflare challenge
        // (e.g. the provider could not parse the challenge page) is reported
        // as cloudflare, so the dead-end dialog offers Verify now.
        note(sourceId, _cfMissReason(sourceId, cfBefore, SweepReason.failed));
        // Windows: its site could not be connected to, so later sweeps ask
        // it last (see [SourceReachability]).
        if (SourceMatcher.preferredIsTryFirst &&
            SourceReachability.isUnreachableError(e)) {
          _matcher.reachability.markUnreachable(sourceId);
        }
      }
      sites.settle(sourceId, attempt != null);
      return attempt;
    }

    // Streams known to date, in candidate order, URL-deduped. Every event
    // carries a copy of this — never the last hit alone.
    final acc = <VideoSource>[];
    final seenUrls = <String>{};
    _Attempt? firstHit;
    var winnerWritten = false;

    // Records one genuine hit and builds its event. Winner cache, last-played
    // and score go to the FIRST genuine hit in candidate order only — the
    // single-winner bookkeeping [_resolve] does. Late arrivals only extend
    // the accumulated list.
    Future<ProgressiveResolve> recordHit(_Attempt attempt) async {
      _checkProviderInventory(zmEpisodeUrl, providerSignature);
      if (!winnerWritten) {
        winnerWritten = true;
        firstHit = attempt;
        _winners[_winKey(zmEpisodeUrl, category)] = (
          episodeUrl: attempt.episodeUrl,
          sourceId: attempt.match.sourceId,
          match: attempt.match,
        );
        if (!attempt.match.pinned) {
          await _store.rememberLastPlayed(p.show, attempt.match.sourceId);
          await _scores?.bump(attempt.match.sourceId);
        }
      }
      _checkProviderInventory(zmEpisodeUrl, providerSignature);
      for (final s in attempt.streams) {
        if (seenUrls.add(s.url)) acc.add(s);
      }
      return ProgressiveResolve(
        match: attempt.match,
        episodeUrl: attempt.episodeUrl,
        streams: [...acc],
        done: false,
      );
    }

    // A manually selected source is the whole playback resolution, not merely
    // the first wave. Finish after its fast links; the player's poll path still
    // collects late mirrors belonging to this same winning provider.
    if (selectedSource != null) {
      final attempt = await ask(selectedSource);
      if (gen != _sweepGen) throw const PlaybackAborted();
      if (attempt != null) {
        final event = await recordHit(attempt);
        yield ProgressiveResolve(
          match: event.match,
          episodeUrl: event.episodeUrl,
          streams: event.streams,
          done: true,
        );
        return;
      }
    }

    final remembered = selectedSource == null
        ? _rememberedPlaybackSource(p.show, ordered)
        : null;
    for (final candidates in sites.withRetry(
      _candidateWaves(
        selectedSource == null ? ordered : const <String>[],
        firstAlone: remembered != null,
      ),
    )) {
      // Same bargain as [_resolve]: a wave already in flight cannot be
      // recalled, so leaving stops the NEXT wave, not this one.
      if (gen != _sweepGen) {
        throw const PlaybackAborted();
      }

      // The cheap, synchronous rules first — same pre-filter as [_resolve],
      // so a skipped source never occupies a slot in the wave.
      final wave = <String>[];
      for (final sourceId in candidates) {
        if (dead.contains(sourceId)) {
          note(sourceId, SweepReason.streamsDead);
          continue;
        }
        if (_skipForCloudflare(sourceId)) {
          note(sourceId, SweepReason.cloudflare);
          continue;
        }
        if (_health.isSkippable(sourceId)) {
          note(sourceId, SweepReason.unhealthy);
          continue;
        }
        // A source pinned to this title by hand is never skipped for an earlier
        // timeout: they asked for it, so it gets tried (and may fail) each time.
        if (sourceId != _matcher.pinnedSource(p.show) &&
            _recentlyOverBudget(sourceId)) {
          note(sourceId, SweepReason.cooldown);
          continue;
        }
        if (_duplicateSite(sourceId, sites)) {
          debugPrint(
            '[playback] resolveProgressive · hold $sourceId (same site as '
            'a source already asked)',
          );
          continue;
        }
        wave.add(sourceId);
      }
      if (wave.isEmpty) continue;

      // Asked at once, yielded in candidate order: every landing is parked by
      // candidate id and the wave drains from the front, so a hit is yielded
      // only once all higher-priority candidates in the wave have answered.
      // Windows: only for [_headStart]; after that any ready hit is yielded.
      final pending = <String, Future<_Attempt?>>{
        for (final id in wave) id: ask(id),
      };
      final verdicts = <String, _Attempt?>{};
      final yielded = <String>{};
      var cursor = 0;
      final headStartOver = Completer<void>();
      final headStartTimer = _patient && wave.length > 1
          ? Timer(_headStart, headStartOver.complete)
          : null;
      var released = false;
      try {
        while (verdicts.length < pending.length) {
          // Fresh wrappers each round over the same ask futures; the landed
          // VALUE carries its candidate id, so attribution can never slip no
          // matter how many asks complete in the same microtask. Keyed by
          // candidate id — never by list position. An empty id is the head
          // start running out.
          final landed = await Future.any([
            for (final entry in pending.entries)
              if (!verdicts.containsKey(entry.key))
                entry.value.then<({String id, _Attempt? attempt})>(
                  (a) => (id: entry.key, attempt: a),
                ),
            if (headStartTimer != null && !released)
              headStartOver.future.then<({String id, _Attempt? attempt})>(
                (_) => (id: '', attempt: null),
              ),
          ]);
          if (landed.id.isEmpty) {
            released = true;
          } else {
            verdicts[landed.id] = landed.attempt;
          }
          // Same post-wait check as [_resolve]: the wave races the abort
          // signal, so a null here may mean the viewer left, not a miss.
          if (gen != _sweepGen) {
            throw const PlaybackAborted();
          }
          while (cursor < wave.length && verdicts.containsKey(wave[cursor])) {
            final id = wave[cursor++];
            final attempt = verdicts[id];
            if (attempt == null || !yielded.add(id)) continue;
            yield await recordHit(attempt);
          }
          if (released) {
            // Windows: the top source had its head start. Whatever is ready
            // plays now; slower higher sources only add their links later.
            for (final id in wave) {
              final attempt = verdicts[id];
              if (attempt == null || !yielded.add(id)) continue;
              debugPrint(
                '[playback] resolveProgressive · $id ready after the '
                '${_headStart.inSeconds}s head start — playing it',
              );
              yield await recordHit(attempt);
            }
          }
        }
      } finally {
        headStartTimer?.cancel();
      }
      // A remembered show needs only its own source's mirrors; polling still
      // collects late links. A failed remembered source falls through normally.
      if (firstHit != null &&
          (stopAfterFirstWave ||
              (remembered != null && candidates.singleOrNull == remembered))) {
        break;
      }
    }

    // Windows: every wave came back empty but some sources only ran out of
    // budget. Keep waiting for them instead of calling the episode missing.
    if (firstHit == null && slow.isNotEmpty) {
      final late = await _awaitSlowSources(
        'resolveProgressive',
        slow,
        abortFuture,
      );
      if (gen != _sweepGen) throw const PlaybackAborted();
      if (late != null) yield await recordHit(late);
    }

    final done = firstHit;
    if (done == null) {
      // Nothing answered — the same verdicts the full sweep reports, and
      // the same short-lived memory so the next tap answers instantly.
      final blocked = _matcher.cfBlockedUrl(p.show.kind);
      if (blocked != null && !hadTitleMatch) {
        debugPrint(
          '[playback] resolveProgressive · CF blocked for kind=${p.show.kind} '
          'url=$blocked',
        );
      }
      _checkProviderInventory(zmEpisodeUrl, providerSignature);
      _noSource[_winKey(zmEpisodeUrl, category)] = (
        at: DateTime.now(),
        hadTitleMatch: hadTitleMatch,
        providers: providerSignature,
      );
      if (hadTitleMatch) {
        throw EpisodeNotAvailable(
          p.show,
          p.episode,
          hadTitleMatch: true,
          outcomes: outcomes,
          selectedSourceName: selectedSource == null
              ? null
              : _sources.displayName(selectedSource),
        );
      }
      throw NoSourceMatch(
        p.show,
        outcomes: outcomes,
        selectedSourceName: selectedSource == null
            ? null
            : _sources.displayName(selectedSource),
      );
    }
    // The full accumulation in candidate order — not the last hit alone.
    // `match` is the recorded winner: the first genuine hit, i.e. what the
    // full sweep would have returned.
    yield ProgressiveResolve(
      match: done.match,
      episodeUrl: done.episodeUrl,
      streams: [...acc],
      done: true,
    );
  }

  Future<ResolvedPlayback> _resolve(
    String zmEpisodeUrl, {
    required bool fast,
    String category = 'sub',
    bool Function(List<VideoSource> streams)? accept,
  }) async {
    // Read FIRST, before any await. Taken after one and it reads whatever the
    // abort already set, so the sweep it was meant to stop never sees a change
    // and runs to the end — which is the bug, silently reintroduced.
    final gen = _sweepGen;
    // Derived ONCE per sweep, not per candidate: every `then` registers a
    // listener on the completer, and one per candidate would pile up 37 of
    // them each sweep on a signal that usually never fires.
    final abortFuture = _abortSignal.future.then<_Attempt?>((_) => null);
    final p = ZmodeIds.parseEpisode(zmEpisodeUrl);
    if (p == null) {
      debugPrint('[playback] _resolve → ArgumentError: not a zm episode url');
      throw ArgumentError('not a metadata episode url: $zmEpisodeUrl');
    }
    final providerSignature = _providerSignature(zmEpisodeUrl);
    debugPrint(
      '[playback] _resolve · url=$zmEpisodeUrl episode=${p.episode} '
      'show=${p.show.kind}/${p.show.id} fast=$fast',
    );
    final t = await _titleLookup(p.show);
    debugPrint(
      '[playback] _resolve · titleLookup → "${t.title}" '
      '(alt="${t.alt}" malId=${t.malId})',
    );
    // The source the viewer pinned to THIS title by hand — stronger than the
    // mode-wide preference in [_chosenSources], and the only one that stops
    // the sweep below.
    final pinned = _matcher.pinnedSource(p.show);
    final ordered = _orderedCandidates(p.show);
    debugPrint(
      '[playback] _resolve · ${ordered.length} ordered candidates '
      '(${ordered.join(", ")})',
    );
    if (ordered.isEmpty) {
      debugPrint('[playback] _resolve → NoSourceMatch (no candidates)');
      throw NoSourceMatch(p.show);
    }

    final chosen = _chosenSources(p.show);
    final dead =
        _unplayable[_winKey(zmEpisodeUrl, category)] ?? const <String>{};
    final outcomes = <SweepOutcome>[];
    void note(String sourceId, SweepReason reason) => outcomes.add((
      sourceId: sourceId,
      name: _sources.displayName(sourceId),
      reason: reason,
    ));

    var hadTitleMatch = false;

    // Windows: sources past their budget whose requests are still running,
    // waited on once every wave came back empty (see [_awaitSlowSources]).
    final slow = <String, Future<_Attempt?>>{};

    // One candidate, start to finish. Lifted out of the loop VERBATIM so the
    // sweep can run several at once without the per-source rules changing: the
    // try/catch is still per candidate, so one source throwing ("no sources in
    // response") or hanging cannot kill the others.
    // Windows: a playback sweep's Aniyomi calls jump ahead of background
    // ones. A download sweep (accept != null) keeps the normal rank.
    final ticket = accept == null ? _playerTicket(abortFuture) : null;
    final winKey = _winKey(zmEpisodeUrl, category);

    // Windows: sites already asked in this pass, see [_duplicateSite]. A copy
    // held back whose first copy missed is asked in one last wave.
    final sites = _SitePass();

    Future<_Attempt?> ask(String sourceId) async {
      debugPrint('[playback] _resolve · trying $sourceId');
      _Attempt? attempt;
      final budget = _budgetFor(sourceId, chosen, fast: fast);
      final started = DateTime.now();
      // Windows: read before the ask so a challenge raised DURING it shows.
      final cfBefore = CfSolveNeeded.sourceRevision(sourceId);
      // Windows, playback only: take over the show page's warm-up of this
      // very source instead of asking it again.
      final warm = accept == null
          ? _joinWarmup(winKey, sourceId, abortFuture)
          : null;
      // The request itself, kept apart from its budget so Windows can keep
      // listening after the budget runs out.
      final Future<_Attempt?> raw;
      if (warm != null) {
        warm.attach(
          onTitleMatch: () => hadTitleMatch = true,
          onMiss: (reason) =>
              note(sourceId, _cfMissReason(sourceId, cfBefore, reason)),
        );
        raw = warm.request;
      } else {
        raw = runZoned(
          () => _asPlayer(
            ticket,
            () => _tryCandidate(
              p,
              sourceId,
              t,
              fast: fast,
              category: category,
              onTitleMatch: () => hadTitleMatch = true,
              onMiss: (reason) =>
                  note(sourceId, _cfMissReason(sourceId, cfBefore, reason)),
            ),
          ),
          zoneValues: {patientLinksKey: chosen.contains(sourceId)},
        );
        _trackCloudflare(sourceId, cfBefore, raw, (a) => a != null);
      }
      try {
        final call = raw.timeout(budget);
        if (accept == null) {
          // Stop WAITING when the viewer leaves. The request underneath is not
          // cancellable, so it finishes in the background and its answer is
          // dropped — exactly what already happens to an over-budget one.
          attempt = await Future.any<_Attempt?>([call, abortFuture]);
          // The loser still completes. Swallow it, or the TimeoutException
          // nobody is waiting for surfaces as an unhandled async error.
          if (attempt == null) {
            unawaited(call.then<void>((_) {}, onError: (_) {}));
          }
        } else {
          // A filtered sweep (downloading) is nobody's foreground wait, and
          // abortSweeps deliberately leaves it alone — see its doc. Closing
          // the player must not cancel a download.
          attempt = await call;
        }
        if (attempt != null) {
          _slowStrikes.remove(sourceId);
          // Windows: it answered with links, so its site is reachable.
          if (SourceMatcher.preferredIsTryFirst) {
            _matcher.reachability.markReachable(sourceId);
          }
        }
      } on TimeoutException {
        _overBudgetHit(sourceId, raw, started);
        note(sourceId, SweepReason.timedOut);
        if (_patient) {
          // Playback only: a download sweep keeps walking as before.
          if (accept == null) slow[sourceId] = raw;
          debugPrint(
            '[playback] _resolve · $sourceId → over ${budget.inSeconds}s '
            'budget, still listening for its answer '
            '(window ${lifecycleLabel()})',
          );
        } else {
          debugPrint(
            '[playback] _resolve · $sourceId → over ${budget.inSeconds}s '
            'budget, skipping it for ${overBudgetCooldown.inMinutes}m '
            '(window ${lifecycleLabel()})',
          );
        }
      } catch (e) {
        // Windows: a throw right after a fresh Cloudflare challenge is
        // reported as cloudflare (see [_cfMissReason]); otherwise "failed".
        note(sourceId, _cfMissReason(sourceId, cfBefore, SweepReason.failed));
        // Windows: its site could not be connected to (episode list or links
        // request), so later sweeps ask it last (see [SourceReachability]).
        if (SourceMatcher.preferredIsTryFirst &&
            SourceReachability.isUnreachableError(e)) {
          _matcher.reachability.markUnreachable(sourceId);
        }
        debugPrint(
          '[playback] _resolve · $sourceId → error during resolution: $e',
        );
      }
      sites.settle(sourceId, attempt != null);
      return attempt;
    }

    // Walked in WAVES rather than one at a time. A sweep that finds nothing
    // used to be the sum of every candidate's wait; now it is the sum of each
    // wave's slowest member, which is what a failing Play tap actually costs.
    //
    // Deliberately small. The sweep stops at the first source that answers, so
    // a wave of ten would fire ten requests where one would have done on every
    // title that works — paying on the common case to speed up the rare one.
    // Three is enough to cut the wait meaningfully and small enough that the
    // waste is a rounding error.
    //
    // Results are read back in CANDIDATE order, never completion order: the
    // list is the viewer's own priority, and letting whichever source answers
    // first win would quietly replace their ordering with a race.
    final remembered = accept == null
        ? _rememberedPlaybackSource(p.show, ordered)
        : null;

    // Set when the sweep stopped at a hand-picked source that did not answer.
    var pinnedStopped = false;

    // The playback winner: remembered for poll/prefetch and per-title ranking.
    Future<ResolvedPlayback> settle(_Attempt attempt) async {
      // Written here rather than inside _tryCandidate so an abandoned
      // (timed-out) candidate that finishes later can never overwrite the
      // winner of the source we actually settled on.
      _winners[_winKey(zmEpisodeUrl, category)] = (
        episodeUrl: attempt.episodeUrl,
        sourceId: attempt.match.sourceId,
        match: attempt.match,
      );
      // Per-title only — remembered for THIS show's own re-ranking (see
      // `_orderedCandidates`). This must never write the kind-wide
      // `ZSourcePrefs` default: that's an explicit, rare user choice (the
      // "source went quiet" recovery picker), and a single successful
      // Auto Resolve play silently promoting itself to play EVERY title of
      // the kind is exactly the bug this design fixes.
      if (!attempt.match.pinned) {
        await _store.rememberLastPlayed(p.show, attempt.match.sourceId);
        await _scores?.bump(attempt.match.sourceId);
      }
      debugPrint(
        '[playback] $zmEpisodeUrl -> ${attempt.match.sourceId} '
        '(${attempt.streams.length} streams)',
      );
      return ResolvedPlayback(
        match: attempt.match,
        episodeUrl: attempt.episodeUrl,
        streams: attempt.streams,
        show: p.show,
        episode: p.episode,
      );
    }

    outer:
    for (final candidates in sites.withRetry(
      _candidateWaves(ordered, firstAlone: remembered != null),
    )) {
      // Once per wave rather than once per candidate. A wave already in flight
      // cannot be recalled — the requests underneath are not cancellable — so
      // leaving stops the NEXT wave, not this one. That is the same bargain as
      // before, just measured in threes.
      if (accept == null && gen != _sweepGen) {
        debugPrint(
          '[playback] _resolve · abandoned before source wave — '
          'the viewer left',
        );
        throw const PlaybackAborted();
      }

      // The cheap, synchronous rules first, so a skipped source never occupies
      // a slot in the wave. Each still notes its own reason, and still only
      // for candidates the sweep actually reached — pre-filtering the whole
      // list would report sources it never got to.
      final wave = <String>[];
      for (final sourceId in candidates) {
        // Asked already this episode, and its links would not play. Handing
        // them back a second time is how "every source failed (tried 1)"
        // happened with twenty more sources sitting untouched.
        if (dead.contains(sourceId)) {
          debugPrint(
            '[playback] _resolve · skip $sourceId (its links did not play)',
          );
          note(sourceId, SweepReason.streamsDead);
          continue;
        }
        if (_skipForCloudflare(sourceId)) {
          debugPrint('[playback] _resolve · skip $sourceId (CF blocked)');
          note(sourceId, SweepReason.cloudflare);
          continue;
        }
        if (_health.isSkippable(sourceId)) {
          debugPrint('[playback] _resolve · skip $sourceId (unhealthy)');
          note(sourceId, SweepReason.unhealthy);
          continue;
        }
        // A source pinned to this title by hand is never skipped for an earlier
        // timeout: they asked for it, so it gets tried (and may fail) each time.
        if (sourceId != _matcher.pinnedSource(p.show) &&
            _recentlyOverBudget(sourceId)) {
          debugPrint(
            '[playback] _resolve · skip $sourceId (over budget recently)',
          );
          note(sourceId, SweepReason.cooldown);
          continue;
        }
        // Windows playback: the same site installed twice (JS and Aniyomi)
        // is asked once per pass.
        if (accept == null && _duplicateSite(sourceId, sites)) {
          debugPrint(
            '[playback] _resolve · hold $sourceId (same site as a source '
            'already asked)',
          );
          continue;
        }
        wave.add(sourceId);
      }
      if (wave.isEmpty) continue;

      // `ask` never throws — every failure inside it is caught and returns
      // null — so one bad source in a wave cannot take the others down.
      // Windows playback: the top source gets a head start, then the first
      // ready source wins (see [_waveAnswers]). Never with a hand-pinned
      // source in the wave: nothing may be substituted for that one.
      final answers = await _waveAnswers(
        [for (final id in wave) ask(id)],
        headStart:
            _patient &&
            accept == null &&
            wave.length > 1 &&
            !wave.contains(pinned),
      );
      if (accept == null) _checkProviderInventory(zmEpisodeUrl, providerSignature);

      // Again on the way out, not only on the way in. Every candidate in the
      // wave races the abort signal and comes back null the moment it fires,
      // so the wave itself ends promptly — but if this was the LAST wave the
      // loop would then fall through to the bottom and report "nothing has
      // this episode", which is not what happened. The viewer left.
      if (accept == null && gen != _sweepGen) {
        debugPrint(
          '[playback] _resolve · abandoned mid source wave — '
          'the viewer left',
        );
        throw const PlaybackAborted();
      }

      for (var i = 0; i < wave.length; i++) {
        final sourceId = wave[i];
        final attempt = answers[i];
        if (attempt == null) {
          // A source the viewer PICKED by hand is not a candidate among others.
          // Walking past it to whatever answers next meant pinning AnimePahe and
          // silently getting Netflix 25 seconds later — the substitution was
          // never mentioned, so it read as the pin being ignored. Stop here and
          // let the failure say what happened to the source they chose.
          //
          // Playback only (accept == null): a download sweep is looking for a
          // file any source can provide, not honouring a viewing choice. And
          // only when it FAILED — a pin that answers still hands off to the
          // player's own dead-link failover, which is a different question.
          // gen check first: the viewer LEAVING is not the pin failing, and the
          // top of the loop still has to throw PlaybackAborted for it.
          if (accept == null && sourceId == pinned && gen == _sweepGen) {
            debugPrint(
              '[playback] _resolve · $sourceId was pinned by hand and did not '
              'answer — not substituting another source',
            );
            // The whole sweep, not just this wave: the point is that no OTHER
            // source gets substituted, and the rest of the wave is other
            // sources. Their answers are discarded with the loop.
            pinnedStopped = true;
            break outer;
          }
          continue;
        }

        // The caller can require more than "has streams". Downloading does: a
        // source can play perfectly and still hand back only DASH manifests,
        // which never become a file. Asking here keeps it to ONE sweep that
        // walks every candidate — the alternative was re-running the whole
        // sweep per rejected source, which is quadratic and froze the app.
        if (accept != null && !accept(attempt.streams)) {
          debugPrint(
            '[playback] _resolve · ${attempt.match.sourceId} answered but the '
            'caller rejected its streams — next candidate',
          );
          continue;
        }

        // A filtered sweep answers a narrower question, so it must not become
        // the remembered winner: playback would inherit a source picked for
        // being downloadable rather than for playing well.
        if (accept != null) {
          return ResolvedPlayback(
            match: attempt.match,
            episodeUrl: attempt.episodeUrl,
            streams: attempt.streams,
            show: p.show,
            episode: p.episode,
          );
        }

        return settle(attempt);
      }
    }

    // Windows: every wave came back empty but some sources only ran out of
    // budget. Keep waiting for them instead of calling the episode missing.
    // After a hand-picked source failed, only that source is waited on, so
    // no other source gets substituted for it.
    if (accept == null && slow.isNotEmpty) {
      if (pinnedStopped) slow.removeWhere((id, _) => id != pinned);
      final late = await _awaitSlowSources('_resolve', slow, abortFuture);
      if (gen != _sweepGen) {
        debugPrint(
          '[playback] _resolve · abandoned while waiting for slow sources — '
          'the viewer left',
        );
        throw const PlaybackAborted();
      }
      if (late != null) {
        _checkProviderInventory(zmEpisodeUrl, providerSignature);
        return settle(late);
      }
    }

    final blocked = _matcher.cfBlockedUrl(p.show.kind);
    if (blocked != null && !hadTitleMatch) {
      debugPrint(
        '[playback] _resolve · CF blocked for kind=${p.show.kind} '
        'url=$blocked',
      );
      // Let CloudflareRequiredException propagate from SourceRepository if thrown;
      // cfBlockedUrl covers suppressed searches.
    }

    if (accept == null) _checkProviderInventory(zmEpisodeUrl, providerSignature);
    _noSource[_winKey(zmEpisodeUrl, category)] = (
      at: DateTime.now(),
      hadTitleMatch: hadTitleMatch,
      providers: providerSignature,
    );
    if (hadTitleMatch) {
      debugPrint(
        '[playback] _resolve → EpisodeNotAvailable '
        '(hadTitleMatch=true, episode=${p.episode})',
      );
      throw EpisodeNotAvailable(
        p.show,
        p.episode,
        hadTitleMatch: true,
        outcomes: outcomes,
      );
    }
    debugPrint(
      '[playback] _resolve → NoSourceMatch · '
      '${sweepFailureDetail(outcomes) ?? "every source answered"}',
    );
    throw NoSourceMatch(p.show, outcomes: outcomes);
  }

  /// Returns streams for [zmEpisodeUrl], sweeping sources when needed.
  ///
  /// When a winner is already cached, it is reused regardless of [fast] —
  /// this avoids re-running the full source sweep (title match → episode list
  /// → stream resolve) for the same episode just because the native player's
  /// Server picker calls back for its mirror list. [fast] is still forwarded
  /// to [SourceRepository.sources] so stream URLs are resolved with the fast
  /// path (first usable link) and served from the TTL cache when fresh.
  Future<List<VideoSource>> sources(
    String zmEpisodeUrl, {
    bool fast = false,
    String category = 'sub',
  }) async {
    final key = _winKey(zmEpisodeUrl, category);
    final hit = _availableWinner(key);
    if (hit != null) {
      // Bounded: the cached winner used to be asked with no limit at all, so
      // one source that stopped answering spun its caller forever with no
      // fallback. Over budget now drops the winner and sweeps the rest.
      final p = ZmodeIds.parseEpisode(zmEpisodeUrl);
      final budget = p == null
          ? _budget
          : _budgetFor(hit.sourceId, _chosenSources(p.show), fast: fast);
      final started = DateTime.now();
      final raw = _sources.sources(
        hit.episodeUrl,
        sourceId: hit.sourceId,
        fast: fast,
      );
      try {
        return await raw.timeout(budget);
      } on TimeoutException {
        debugPrint(
          '[playback] sources · cached ${hit.sourceId} over '
          '${budget.inSeconds}s budget — sweeping the others',
        );
        if (_winners[key] == hit) _winners.remove(key);
        _overBudgetHit(hit.sourceId, raw, started);
      }
    }
    return (await resolveForPlayback(
      zmEpisodeUrl,
      fast: fast,
      category: category,
    )).streams;
  }

  Future<({List<VideoSource> sources, bool done})> polledSources(
    String zmEpisodeUrl, {
    String category = 'sub',
  }) async {
    final key = _winKey(zmEpisodeUrl, category);
    var winner = _availableWinner(key);
    if (winner == null) {
      await resolveForPlayback(zmEpisodeUrl, category: category);
      winner = _availableWinner(key);
    }
    if (winner == null) {
      return (sources: const <VideoSource>[], done: true);
    }
    return _sources.polledSources(winner.episodeUrl, sourceId: winner.sourceId);
  }

  /// Reads the late links of the source that already won [zmEpisodeUrl] in
  /// [category], and nothing else. Unlike [polledSources], it never starts a
  /// new sweep of the sites: when there is no winner for that cut it simply
  /// answers "nothing more". The Windows player's background late-mirror
  /// poll (plan item R5) uses this, so a read during playback can never kick
  /// off a fresh search or read links of the other Sub/Dub cut.
  Future<({List<VideoSource> sources, bool done})> polledWinnerSources(
    String zmEpisodeUrl, {
    String category = 'sub',
  }) async {
    final winner = _availableWinner(_winKey(zmEpisodeUrl, category));
    if (winner == null) {
      return (sources: const <VideoSource>[], done: true);
    }
    return _sources.polledSources(winner.episodeUrl, sourceId: winner.sourceId);
  }

  /// The source that last resolved [zmEpisodeUrl], if any this session.
  String? resolvedSourceId(String zmEpisodeUrl, {String category = 'sub'}) =>
      _availableWinner(_winKey(zmEpisodeUrl, category))?.sourceId;

  /// Drop the cached winner for [zmEpisodeUrl] so the next
  /// [resolveForPlayback] re-sweeps sources instead of reusing the failed one.
  ///
  /// Also clears over-budget cooldowns: an episode tap / Retry is the viewer
  /// asking to try again, so a source that timed out on the previous attempt
  /// must be eligible. Background sweeps keep the cooldown until this runs.
  void invalidateWinner(String zmEpisodeUrl) {
    // Also drops a remembered "nothing has this episode": Retry and the
    // player's own source-switch both come through here, and they must get a
    // real sweep rather than the cached no.
    //
    // EVERY category: the keys carry one now, and a caller retrying an episode
    // means "forget what you know about it", not "forget the sub cut".
    bool mine(String k) => k == zmEpisodeUrl || k.startsWith('$zmEpisodeUrl|');
    // Windows: a pick the viewer just made in "search all sources" survives
    // this call ONCE (see [useProbed]). The player calls this right before
    // opening, and wiping the pick there made it play whatever a fresh sweep
    // found instead. The marker is consumed here, so a later Retry clears it
    // like any other winner.
    final spared = _patient ? _takeProbedPick(zmEpisodeUrl) : null;
    // BOTH maps, independently. A sweep that found nothing leaves a _noSource
    // entry and no winner at all, so walking _winners alone would clear
    // nothing and Retry would keep answering from the remembered no.
    final winners = _winners.keys
        .where(mine)
        .where((k) => k != spared)
        .toList();
    final misses = _noSource.keys.where(mine).toList();
    for (final k in winners) {
      _winners.remove(k);
    }
    for (final k in misses) {
      _noSource.remove(k);
    }
    for (final k in _unplayable.keys.where(mine).toList()) {
      _unplayable.remove(k);
    }
    final clearedBudget = _overBudget.isNotEmpty;
    if (clearedBudget) _overBudget.clear();
    // A tap or Retry starts every source with a clean record again.
    _slowStrikes.clear();
    if (winners.isNotEmpty || misses.isNotEmpty || clearedBudget) {
      debugPrint(
        '[playback] invalidateWinner · $zmEpisodeUrl '
        '(${winners.length} winner(s), ${misses.length} miss(es)'
        '${clearedBudget ? ', over-budget cleared' : ''})',
      );
    }
  }

  /// Windows: winner keys set by [useProbed] that the next [invalidateWinner]
  /// must spare, with when they were set. One-shot and short-lived: a pick
  /// is only spared by the "start fresh" call of the open that follows it.
  final Map<String, DateTime> _probedPick = {};

  /// How long a [useProbed] pick may wait for its player open and still be
  /// spared. Past this the pick is treated like any other winner.
  static const Duration _probedPickLife = Duration(minutes: 2);

  /// Removes and returns the spared winner key for [zmEpisodeUrl], or null
  /// when there is none, it expired, or the winner under it is already gone.
  String? _takeProbedPick(String zmEpisodeUrl) {
    final key = _winKey(zmEpisodeUrl, 'sub');
    final at = _probedPick.remove(key);
    if (at == null || !_winners.containsKey(key)) return null;
    return DateTime.now().difference(at) <= _probedPickLife ? key : null;
  }

  /// Drop every cached winner for [c] — the whole show, not one episode.
  ///
  /// Changing a title's source has to come through here. [_winners] is keyed
  /// per EPISODE and [sources] short-circuits on it without consulting the
  /// pin, so switching source left every episode still resolving through the
  /// source that played last: press play and you got the old source's stream.
  /// It cleared itself on restart, which is the only reason it looked
  /// intermittent rather than broken.
  void invalidateShow(ZCanonical c) {
    final prefix = '${ZmodeIds.showUrl(c)}/ep/';
    // Each map walked on its own. A show whose sweep found nothing has a
    // _noSource entry and no winner, so keying the loop off _winners would
    // leave the remembered "no source" in place and the new source would
    // never get asked.
    final winners = _winners.keys.where((k) => k.startsWith(prefix)).toList();
    final misses = _noSource.keys.where((k) => k.startsWith(prefix)).toList();
    // An in-flight resolve was started for the OLD source; letting it settle
    // would write that source straight back into _winners.
    final flights = _inFlight.keys.where((k) => k.startsWith(prefix)).toList();
    for (final k in winners) {
      _winners.remove(k);
    }
    for (final k in misses) {
      _noSource.remove(k);
    }
    for (final k in flights) {
      _inFlight.remove(k);
    }
    // Windows: a show page warm-up asked the OLD source; nobody may join it.
    for (final k in _warmups.keys.where((k) => k.startsWith(prefix)).toList()) {
      _warmups.remove(k)?.ticket.cancel();
    }
    // Source switch / CF solve — same "try again" intent as an episode tap.
    final clearedBudget = _overBudget.isNotEmpty;
    if (clearedBudget) _overBudget.clear();
    // A tap or Retry starts every source with a clean record again.
    _slowStrikes.clear();
    if (winners.isNotEmpty ||
        misses.isNotEmpty ||
        flights.isNotEmpty ||
        clearedBudget) {
      debugPrint(
        '[playback] invalidateShow · $prefix '
        '(${winners.length} winner(s), ${misses.length} miss(es)'
        '${clearedBudget ? ', over-budget cleared' : ''})',
      );
    }
  }

  /// n-th entry in [eps] (1-based), same positional rule as detail playback.
  static Episode? _episodeAtIndex(List<Episode> eps, int n) {
    final i = n - 1;
    if (i < 0 || i >= eps.length) return null;
    return eps[i];
  }

  /// Answered over a method channel by native code, rather than by the JS
  /// runtime on this isolate — which decides whether a probe can run alongside
  /// its neighbours or has to wait its turn.
  static bool _isNativeSource(String id) =>
      id.startsWith('cs:') ||
      id.startsWith('ani:') ||
      id.startsWith('mihon:') ||
      id.startsWith('lnr:');

  /// Every source [probeEach] is going to ask, in the order it will ask them.
  ///
  /// Exposed so a list can show the whole queue up front — a row appearing out
  /// of nowhere reads as a stall, whereas a pending row turning into an answer
  /// reads as progress, and the count tells you how much is left.
  List<({String id, String name})> candidatesForEpisode(String zmEpisodeUrl) {
    final p = ZmodeIds.parseEpisode(zmEpisodeUrl);
    if (p == null) return const [];
    return [
      for (final id in _orderedCandidates(p.show))
        (id: id, name: _sources.displayName(id)),
    ];
  }

  /// Download search: the same fallback chain playback walks for
  /// [zmEpisodeUrl] (pin, last played, kind default, Source Priority order and
  /// cap), with [preferred] — the source the show page matched — moved to the
  /// front. Each candidate carries the budget playback would give it and
  /// whether it must run serially (in-process JS). Cloudflare-flagged sources
  /// are listed with a skip reason rather than asked, since asking would pop a
  /// blocking challenge over the dialog.
  ///
  /// Windows Aniyomi sources get [downloadAniyomiBudget], but free their
  /// search worker after the budget they had before (freeWorkerAfter) and
  /// may get one more budget while the gate is queueing (extendIf).
  List<
    ({
      String id,
      String name,
      Duration budget,
      bool serial,
      String? skipReason,
      Duration? freeWorkerAfter,
      bool Function(DateTime askedAt)? extendIf,
    })
  >
  downloadCandidates(String zmEpisodeUrl, {String? preferred}) {
    final p = ZmodeIds.parseEpisode(zmEpisodeUrl);
    if (p == null) return const [];
    final ids = _orderedCandidates(p.show).toList();
    if (preferred != null &&
        preferred.isNotEmpty &&
        preferred != ZmodeIds.sourceId &&
        _sources.hasSource(preferred)) {
      ids
        ..remove(preferred)
        ..insert(0, preferred);
    }
    final chosen = _chosenSources(p.show);
    return [
      for (final id in ids)
        (
          id: id,
          name: _sources.displayName(id),
          budget: usesDownloadAniyomiBudget(id)
              ? downloadAniyomiBudget
              : _budgetFor(id, chosen),
          serial: !_isNativeSource(id),
          skipReason: _skipForCloudflare(id) ? 'Cloudflare check needed' : null,
          freeWorkerAfter: usesDownloadAniyomiBudget(id)
              ? _budgetFor(id, chosen)
              : null,
          extendIf: usesDownloadAniyomiBudget(id)
              ? downloadAniyomiExtendIf
              : null,
        ),
    ];
  }

  /// One source's whole download attempt for [zmEpisodeUrl] — title match,
  /// episode list, every mirror (not the fast first link). Null when the
  /// source has no match/episode/links. Unbounded on purpose: the download
  /// search applies each candidate's budget so it can report progress.
  /// Never touches the winner cache, miss memory or scores: picking a file to
  /// download is not a playback verdict.
  Future<
    ({
      String sourceId,
      String showUrl,
      String episodeUrl,
      List<VideoSource> streams,
    })?
  >
  attemptForDownload(
    String zmEpisodeUrl,
    String sourceId, {
    String category = 'sub',
  }) async {
    final p = ZmodeIds.parseEpisode(zmEpisodeUrl);
    if (p == null) return null;
    final t = await _titleLookup(p.show);
    // Windows: a download ask feeds the same Cloudflare cooldown as playback.
    final cfBefore = CfSolveNeeded.sourceRevision(sourceId);
    final pending = _passively(
      () => _tryCandidate(
        p,
        sourceId,
        t,
        fast: false,
        category: category,
        onTitleMatch: () {},
        onMiss: (_) {},
      ),
    );
    _trackCloudflare(sourceId, cfBefore, pending, (a) => a != null);
    final a = await pending;
    if (a == null) return null;
    return (
      sourceId: a.match.sourceId,
      showUrl: a.match.showUrl,
      episodeUrl: a.episodeUrl,
      streams: a.streams,
    );
  }

  /// One candidate's verdict, as [probeEach] reports it.
  ///
  /// [streams] non-empty means this source can play the episode right now.
  /// [checking] is true for the row emitted BEFORE the work starts, so a list
  /// can show which source is being asked rather than a bare spinner.
  /// Bounded by TIME, not by a count of sources.
  ///
  /// Counting was the wrong dial. Measured on device, most candidates answer
  /// in 0-1ms — they have a remembered miss for this title and cost nothing to
  /// ask. Capping at twelve *sources* therefore spent the whole allowance on
  /// free questions and stopped before the interesting ones, so the viewer had
  /// to keep pressing "Keep checking" to get through a list that would have
  /// finished on its own in seconds.
  ///
  /// [wallClock] bounds the pass instead, which is what actually protects
  /// someone with a hundred sources: cheap ones stay free, and only genuinely
  /// slow ones eat the budget. [skip] lets a caller resume past a stop.
  ///
  /// Each candidate is a real scrape, and JS providers run on this isolate —
  /// so the yield between them is not politeness, it is the only chance the UI
  /// gets to draw the answer that just landed.
  Stream<SourceProbe> probeEach(
    String zmEpisodeUrl, {
    Duration wallClock = const Duration(seconds: 20),
    Set<String> skip = const {},
  }) => _probeEach(zmEpisodeUrl, wallClock: wallClock, skip: skip);

  /// Windows: [probeEach] plus [extra] sources outside the normal candidate
  /// list, asked after it (once each, only while installed). The "search all
  /// sources" sheet uses it to also ask the sources switched off for Auto
  /// Resolve, since asking there is the viewer's deliberate, on-demand
  /// choice. A separate method (not a new [probeEach] argument) so classes
  /// that override [probeEach] keep compiling and behaving as before.
  Stream<SourceProbe> probeEachWithExtra(
    String zmEpisodeUrl, {
    required Iterable<String> extra,
    Duration wallClock = const Duration(seconds: 20),
    Set<String> skip = const {},
  }) =>
      _probeEach(zmEpisodeUrl, wallClock: wallClock, skip: skip, extra: extra);

  Stream<SourceProbe> _probeEach(
    String zmEpisodeUrl, {
    required Duration wallClock,
    required Set<String> skip,
    Iterable<String> extra = const [],
  }) {
    final out = StreamController<SourceProbe>();
    final clock = Stopwatch()..start();
    var stopped = false;
    bool full() => stopped || out.isClosed || clock.elapsed > wallClock;

    Future<void> run() async {
      final p = ZmodeIds.parseEpisode(zmEpisodeUrl);
      if (p == null) return;
      final t = await _titleLookup(p.show);
      final all = _orderedCandidates(
        p.show,
      ).where((id) => !skip.contains(id)).toList();
      // Extra sources go last, once each, and only while still installed.
      for (final id in extra) {
        if (!skip.contains(id) && !all.contains(id) && _sources.hasSource(id)) {
          all.add(id);
        }
      }
      debugPrint(
        '[probe] ── pass start · ${all.length} to ask · '
        'up to ${wallClock.inSeconds}s',
      );

      /// True when this one blew its budget — the JS lane uses that to stop.
      Future<bool> probeOne(String sourceId) async {
        if (full()) return false;
        final name = _sources.displayName(sourceId);
        if (_skipForCloudflare(sourceId) ||
            _health.isSkippable(sourceId) ||
            _recentlyOverBudget(sourceId)) {
          if (!out.isClosed) {
            out.add(SourceProbe(sourceId: sourceId, name: name, skipped: true));
          }
          return false;
        }
        // Re-checked here, not just on entry: several probes are in flight at
        // once, and a hit landing while this one was queued means it is no
        // longer wanted.
        if (full()) return false;
        if (!out.isClosed) {
          out.add(SourceProbe(sourceId: sourceId, name: name, checking: true));
        }
        Episode? srcEp;
        SourceMatch? match;
        // Timed and logged per source: without this the probe was invisible in
        // a device log — a ten-second stall showed up as a gap between two
        // unrelated lines, with nothing saying who was being waited on.
        final sw = Stopwatch()..start();
        var how = 'no';
        final started = DateTime.now();
        Future<(SourceMatch?, Episode?)>? raw;
        try {
          // Passive: a survey must never pop the blocking Cloudflare WebView.
          // One challenged source did exactly that and stalled the app for
          // twelve seconds — after its own probe had already been abandoned.
          // Challenged sources are recorded via CfSolveNeeded instead, so the
          // solve can still be offered when the viewer actually picks one.
          final cfBefore = CfSolveNeeded.sourceRevision(sourceId);
          raw = _passively(() => _hasEpisode(p, sourceId, t));
          // Windows: a listing found clears the Cloudflare cooldown, a miss
          // behind a fresh challenge starts it (see [_trackCloudflare]).
          _trackCloudflare(sourceId, cfBefore, raw, (r) => r.$2 != null);
          (match, srcEp) = await raw.timeout(probeBudget);
          how = srcEp != null ? 'HAS' : 'no';
        } on TimeoutException {
          // Windows: a slow 5s browse probe alone no longer skips the source
          // for playback; see [_overBudgetHit].
          _overBudgetHit(sourceId, raw ?? Future<Object?>.value(), started);
          how = 'timeout';
        } catch (e) {
          how = 'error: $e';
        }
        debugPrint('[probe] $sourceId → $how (${sw.elapsedMilliseconds}ms)');
        final timedOut = how == 'timeout';
        if (!out.isClosed) {
          out.add(
            SourceProbe(
              sourceId: sourceId,
              name: name,
              episodeUrl: srcEp?.url,
              match: match,
            ),
          );
        }
        return timedOut;
      }

      // TWO LANES, because the sources are not alike.
      //
      // CloudStream, Aniyomi and Mihon answer over a method channel — the work
      // happens on a native thread pool, so several at once cost this isolate
      // nothing but the replies. Those go in parallel, a few at a time.
      //
      // JS providers run in flutter_js ON this isolate, and calls to it are
      // deliberately serialized (running them concurrently is what used to
      // SIGABRT the runtime). Those stay one at a time — "parallel" there
      // would not be faster, it would be a crash.
      //
      // The two lanes run together, so a slow JS provider no longer holds up
      // twenty native ones behind it.
      final native = <String>[];
      final js = <String>[];
      for (final id in all) {
        (_isNativeSource(id) ? native : js).add(id);
      }

      // Workers pulling from a shared queue, NOT batches of five: a batch is
      // only as fast as its slowest member, so one source sitting on its whole
      // budget stalled four others that had already answered. A worker that
      // finishes takes the next id immediately.
      var next = 0;
      Future<void> nativeWorker() async {
        while (!full()) {
          if (next >= native.length) return;
          final id = native[next++];
          await probeOne(id);
          await Future<void>.delayed(Duration.zero);
        }
      }

      Future<void> nativeLane() =>
          Future.wait([for (var i = 0; i < 5; i++) nativeWorker()]);

      Future<void> jsLane() async {
        for (final id in js) {
          if (full()) return;
          final timedOut = await probeOne(id);
          // ONE timeout ends this lane for the pass.
          //
          // `.timeout()` abandons the WAIT, not the work: a JS call that blew
          // its budget is still running on the shared runtime, so the next JS
          // probe queues behind it and burns its own budget waiting for a
          // runtime that is still busy. Measured on device: animekai timed out
          // at 5.001s and hianime timed out at 5.001s immediately after —
          // ten seconds to learn nothing, from a source that had answered in
          // 620ms earlier in the same session.
          //
          // The remaining JS sources are left UNASKED rather than reported as
          // misses, and "Keep checking" retries them once the runtime is free.
          if (timedOut) {
            debugPrint(
              '[probe] JS lane stopped — runtime busy after $id timed out',
            );
            return;
          }
          await Future<void>.delayed(Duration.zero);
        }
      }

      await Future.wait([nativeLane(), jsLane()]);
    }

    out.onCancel = () => stopped = true;
    unawaited(
      run().whenComplete(() {
        if (!out.isClosed) out.close();
      }),
    );
    return out.stream;
  }

  /// Streams for [zmEpisodeUrl] from EXACTLY [sourceId] — no sweep, no
  /// remembered winner.
  ///
  /// For callers that already know which source they mean. Downloading is the
  /// one that matters: the record stores the source the user was looking at,
  /// asked for it by name, and got whichever source last PLAYED the episode
  /// instead, because the name was dropped on the way through. Returns an
  /// empty list when that source doesn't have it, rather than quietly
  /// substituting another — a download from a source you didn't choose is the
  /// bug, not the fallback.
  Future<List<VideoSource>> sourcesFrom(
    String zmEpisodeUrl,
    String sourceId, {
    bool fast = false,
    String category = 'sub',
  }) async {
    final p = ZmodeIds.parseEpisode(zmEpisodeUrl);
    if (p == null) return const [];
    Future<List<VideoSource>> body() async {
      final t = await _titleLookup(p.show);
      final (match, ep) = await _hasEpisode(p, sourceId, t, category: category);
      if (match == null || ep == null) {
        debugPrint('[playback] sourcesFrom · $sourceId has no ep ${p.episode}');
        return const [];
      }
      return _sources.sources(ep.url, sourceId: match.sourceId, fast: fast);
    }

    // Bounded like a sweep candidate. Unbounded, a hung source held every
    // caller (download re-resolve, the Windows download dialog) forever.
    // Always the full limit, even for a fast ask: a named source has no sweep
    // and no "keep listening" behind it, so on Windows the shorter playback
    // limit (plan item C2) would turn a slow first link into "nothing found".
    final budget = _budgetFor(sourceId, _chosenSources(p.show));
    try {
      return await body().timeout(budget);
    } on TimeoutException {
      debugPrint(
        '[playback] sourcesFrom · $sourceId → over ${budget.inSeconds}s budget '
        '(window ${lifecycleLabel()})',
      );
      return const [];
    }
  }

  /// Warms Continue Watching from the source already remembered for this
  /// title, without starting an Auto Resolve sweep.
  ///
  /// A background prewarm is speculative work: if the remembered source no
  /// longer has the episode, leave playback to handle that after a real tap.
  /// Contacting fallback sources here makes merely opening Home run provider
  /// searches the viewer never requested.
  Future<List<VideoSource>> prewarmRememberedSource(
    String zmEpisodeUrl, {
    String category = 'sub',
  }) async {
    final parsed = ZmodeIds.parseEpisode(zmEpisodeUrl);
    if (parsed == null) return const [];
    final remembered = _store.bestFor(
      parsed.show,
      available: _sources.hasSource,
    );
    if (remembered == null) return const [];
    final title = await _titleLookup(parsed.show);
    await _hasEpisode(parsed, remembered.sourceId, title, category: category);
    return const [];
  }

  /// [body] with the blocking Cloudflare solver disabled, when the JS provider
  /// manager is available to disable it. A no-op otherwise (tests, TV boot)
  /// rather than a hard dependency — suppression is an optimisation, never a
  /// correctness gate.
  Future<T> _passively<T>(Future<T> Function() body) =>
      sl.isRegistered<ProviderManager>()
      ? sl<ProviderManager>().asPassiveSweep(body)
      : body();

  /// Does [sourceId] LIST this episode? Deliberately stops there.
  ///
  /// The expensive half of resolving a source is the streams: server
  /// enumeration, the extractor round-trips, the host that answers in its own
  /// time. Measured on device, that turned a single probe into three to
  /// thirteen seconds — for a list whose only question is "who has it".
  ///
  /// So this asks the title and the episode list and stops. The answer is
  /// slightly optimistic — a source can list an episode and still have no
  /// working server — but that is the failure the player already handles with
  /// failover and an honest message, and it is worth trading for a list that
  /// answers in well under a second per source.
  Future<(SourceMatch?, Episode?)> _hasEpisode(
    ({ZCanonical show, int episode}) p,
    String sourceId,
    ({String title, String? alt, int? malId}) t, {
    String category = 'sub',
  }) async {
    final match = await _matcher.matchOn(
      p.show,
      sourceId,
      title: t.title,
      altTitle: t.alt,
      malId: t.malId,
    );
    if (match == null) return (null, null);
    final eps = await _sources.episodes(
      match.showUrl,
      sourceId: match.sourceId,
      category: category,
    );
    return (match, _episodeAtIndex(eps, p.episode));
  }

  /// Make [sourceId]'s already-probed result the one playback uses, so opening
  /// the player after a pick doesn't re-resolve anything.
  /// The winner cache holds only (episode url, source id), so a probe that
  /// stopped short of the streams is enough — the player resolves them for the
  /// one source that was picked, which is the work that had to happen anyway.
  Future<void> useProbed(String zmEpisodeUrl, SourceProbe probe) async {
    final url = probe.episodeUrl;
    final m = probe.match;
    if (url == null || m == null) return;
    if (_patient) {
      // Windows: store the pick under the key every reader uses
      // ([_winKey], category 'sub' because [probeEach] always asks the sub
      // list). The bare url below is never read, so on the phone a pick from
      // the sheet is silently re-swept; that plain key bug is left for the
      // phone code's owners. The pick is also marked so the player's
      // "start fresh" [invalidateWinner], which runs right before it opens,
      // spares it once instead of wiping it.
      final key = _winKey(zmEpisodeUrl, 'sub');
      _noSource.remove(key);
      _winners[key] = (episodeUrl: url, sourceId: m.sourceId, match: m);
      _probedPick[key] = DateTime.now();
    } else {
      _noSource.remove(zmEpisodeUrl);
      _winners[zmEpisodeUrl] = (
        episodeUrl: url,
        sourceId: m.sourceId,
        match: m,
      );
    }
    final p = ZmodeIds.parseEpisode(zmEpisodeUrl);
    if (p != null && !m.pinned) {
      await _store.rememberLastPlayed(p.show, m.sourceId);
      await _scores?.bump(m.sourceId);
    }
  }

  /// One candidate's whole attempt — title match, episode list, streams — as a
  /// single future, so [perSourceBudget] can cap all three together. Null when
  /// this source simply doesn't have the title or the episode; it throws only
  /// when the source itself failed.
  Future<_Attempt?> _tryCandidate(
    ({ZCanonical show, int episode}) p,
    String sourceId,
    ({String title, String? alt, int? malId}) t, {
    required bool fast,
    required void Function() onTitleMatch,
    required void Function(SweepReason) onMiss,
    String category = 'sub',
  }) async {
    final match = await _matcher.matchOn(
      p.show,
      sourceId,
      title: t.title,
      altTitle: t.alt,
      malId: t.malId,
    );
    if (match == null) {
      debugPrint('[playback] _resolve · $sourceId → no title match');
      onMiss(SweepReason.noTitleMatch);
      return null;
    }
    onTitleMatch();

    final srcEp = _episodeAtIndex(
      await _sources.episodes(
        match.showUrl,
        sourceId: match.sourceId,
        category: category,
      ),
      p.episode,
    );
    if (srcEp == null) {
      debugPrint(
        '[playback] _resolve · $sourceId → episode ${p.episode} not found',
      );
      onMiss(SweepReason.episodeMissing);
      return null;
    }

    final streams = await _sources.sources(
      srcEp.url,
      sourceId: match.sourceId,
      fast: fast,
    );
    if (streams.isEmpty) {
      debugPrint(
        '[playback] _resolve · $sourceId → 0 streams for ep ${p.episode}',
      );
      onMiss(SweepReason.noStreams);
      return null;
    }
    return _Attempt(match: match, episodeUrl: srcEp.url, streams: streams);
  }

  String? _rememberedPlaybackSource(ZCanonical c, List<String> ordered) {
    if (ordered.isEmpty ||
        (c.kind == ZKind.manga || c.kind == ZKind.novel) ||
        _matcher.sourceForTitle(c) != null) {
      return null;
    }
    final last = _store.lastPlayed(c);
    if (last == null || ordered.first != last) return null;
    final match = _store.get(c, last);
    return match != null && match.showUrl.isNotEmpty ? last : null;
  }

  /// Try the remembered source without starting unrelated provider requests.
  Iterable<List<String>> _candidateWaves(
    List<String> ordered, {
    bool firstAlone = false,
  }) sync* {
    var start = 0;
    if (firstAlone && ordered.isNotEmpty) {
      yield [ordered.first];
      start = 1;
    }
    for (; start < ordered.length; start += sweepWaveSize) {
      yield ordered.skip(start).take(sweepWaveSize).toList();
    }
  }

  List<String> _orderedCandidates(ZCanonical c) {
    final all = _candidates(c.kind);
    final ids = all.map((s) => s.id).toList();
    final pinned = _matcher.pinnedSource(c);
    // Automatic content filtering must not erase a source picked by hand.
    // An uninstalled pin stays excluded rather than resurrecting a dead source.
    if (pinned != null && !ids.contains(pinned) && _sources.hasSource(pinned)) {
      ids.insert(0, pinned);
    }
    if (ids.isEmpty) return const [];
    final last = _store.lastPlayed(c);
    final preferred = _prefs.get(c.kind);
    // Windows: the preferred source (Settings > Source Priority, "try first")
    // outranks the source that merely happened to play last, so one lucky
    // play no longer overrides the user's setting. Only when a preferred
    // source is set, is a candidate here, and differs from last-played; then
    // last-played is no longer first, so it is not asked alone either (see
    // [_rememberedPlaybackSource]) and the first wave is the normal 3-wide
    // one. Phone/TV keep last-played first.
    final preferredFirst =
        SourceMatcher.preferredIsTryFirst &&
        preferred != null &&
        preferred != last &&
        ids.contains(preferred);

    // Windows: sources whose site could not be reached recently go after
    // every other automatic candidate (see [SourceReachability]). Never the
    // hand-pinned or preferred source: the viewer chose those.
    final reach = _matcher.reachability;
    // Starts loading the marks saved by an earlier launch, once; this sweep
    // uses whatever is in memory already.
    if (SourceMatcher.preferredIsTryFirst) unawaited(reach.ensureLoaded());
    bool unreachable(String id) =>
        SourceMatcher.preferredIsTryFirst &&
        id != pinned &&
        id != preferred &&
        reach.isMarked(id);

    int rank(String id) {
      if (id == pinned) return 0;
      if (unreachable(id)) return 6 + _healthRank(id);
      if (preferredFirst) {
        if (id == preferred) return 1;
        if (id == last) return 2;
      } else {
        if (id == last) return 1;
        if (id == preferred) return 2;
      }
      return 3 + _healthRank(id);
    }

    // Position in the incoming list IS the user's Source Priority order (see
    // `orderedCandidates` in zmode_module). Dart's List.sort is only stable
    // below 32 elements — past that it switches to quicksort — and a real
    // library has more candidates than that, so ranking without an explicit
    // positional tiebreak silently scrambled the priority the user set.
    final position = {for (var i = 0; i < ids.length; i++) ids[i]: i};
    final sorted = ids.toList()
      ..sort((a, b) {
        final byRank = rank(a).compareTo(rank(b));
        return byRank != 0 ? byRank : position[a]!.compareTo(position[b]!);
      });
    // Bounded by the SAME number the Source Priority screen shows. It used to
    // cap only the title-match sweep, so "Try the top 3 sources" still asked
    // all 32 here — the setting meant one thing on that screen and another in
    // the player, which makes it not a setting.
    //
    // A pinned source and the last one that played rank 0 and 1 above (on
    // Windows the preferred source can take 1 and last-played 2), so the
    // sources most likely to work are inside any cap, however small.
    //
    // The cost, deliberately taken: set it low and if those few serve dead
    // links the episode does not play, even though a source further down
    // would have. The failure sheet says only the top sources were checked,
    // and the slider is the fix. A hidden floor here would put the lie back.
    return sorted.take(_sweepCap(c.kind)).toList();
  }

  /// How many sources a sweep may walk, from the user's Source Priority
  /// setting. Falls back to the whole list where that store is not registered
  /// — several tests build this resolver without DI, and bounding them to a
  /// number they never set would change what they are testing.
  int _sweepCap(ZKind kind) => sl.isRegistered<SourceOrderPrefs>()
      ? sl<SourceOrderPrefs>().cap(kind)
      : 1 << 30;

  int _healthRank(String id) => switch (_health.statusOf(id)) {
    SourceHealth.ok => 0,
    SourceHealth.slow => 1,
    SourceHealth.dead => 2,
  };
}

/// One candidate's successful attempt, before it is promoted to the sweep's
/// answer. Separate from [ResolvedPlayback] because it carries only what the
/// candidate itself produced — the show/episode are the sweep's to add.
class _Attempt {
  const _Attempt({
    required this.match,
    required this.episodeUrl,
    required this.streams,
  });
  final SourceMatch match;
  final String episodeUrl;
  final List<VideoSource> streams;
}

/// One source's answer while [PlaybackResolver.probeEach] walks the list.
class SourceProbe {
  const SourceProbe({
    required this.sourceId,
    required this.name,
    this.pending = false,
    this.checking = false,
    this.skipped = false,
    this.episodeUrl,
    this.match,
  });

  final String sourceId;
  final String name;

  /// Queued but not reached yet. Never emitted by [PlaybackResolver.probeEach]
  /// — the sheet seeds its list with these from [candidatesForEpisode] so the
  /// whole queue is visible from the first frame.
  final bool pending;

  /// Emitted before the work starts, so the row can show what's happening.
  final bool checking;

  /// Never asked: Cloudflare-blocked, marked unhealthy, or over budget too
  /// recently. Reported rather than hidden — "not asked" is not "hasn't got it".
  final bool skipped;

  final String? episodeUrl;
  final SourceMatch? match;

  /// This source lists the episode. Not a promise that it will play — see
  /// [PlaybackResolver._hasEpisode] for why the check stops there.
  bool get hasEpisode => episodeUrl != null;
}

/// Windows: the bookkeeping one playback pass keeps about sites installed
/// twice (see [PlaybackResolver._duplicateSite]).
class _SitePass {
  /// The first source asked per normalised site name.
  final Map<String, String> firstBySite = {};

  /// Per source asked in this pass: true when it answered with playable
  /// links, false when it missed. Missing while it still runs.
  final Map<String, bool> answered = {};

  /// Copies held back, each with the first copy it waits on.
  final Map<String, String> held = {};

  /// Sources this pass sent out.
  final Set<String> _launched = {};

  /// Records [sourceId] as sent out and returns false ("not a duplicate"),
  /// so [PlaybackResolver._duplicateSite] can end with it.
  bool launch(String sourceId) {
    _launched.add(sourceId);
    return false;
  }

  /// Records how [sourceId]'s ask ended.
  void settle(String sourceId, bool hadLinks) => answered[sourceId] = hadLinks;

  /// [waves], then one more wave of the held-back copies whose first copy
  /// missed. Lazy, so the extra wave is worked out only after the last
  /// planned wave was asked (and only reached when the pass did not stop).
  Iterable<List<String>> withRetry(Iterable<List<String>> waves) sync* {
    yield* waves;
    final again = [
      for (final e in held.entries)
        if (!_launched.contains(e.key) && answered[e.value] == false) e.key,
    ];
    if (again.isNotEmpty) yield again;
  }
}

/// Windows: one hidden warm-up started by the show page for the source it
/// matched (see [PlaybackResolver.prefetchMatched]), which a Play press can
/// take over instead of asking that source again.
class _Warmup {
  _Warmup(this.sourceId, this.ticket);

  /// The only source this warm-up asks.
  final String sourceId;

  /// Ranks and drops its Aniyomi calls (see [AniyomiCallGate]).
  final AniyomiCallTicket ticket;

  /// When it started; see [fresh].
  final DateTime at = DateTime.now();

  /// The request itself; may throw like any sweep candidate.
  late Future<_Attempt?> request;

  /// [request] with every error turned into null, for the warm-up's own wait.
  late Future<_Attempt?> raw;

  /// Set once a sweep took it over; the show page closing no longer drops it.
  bool joined = false;

  /// True when the request threw.
  bool failed = false;

  /// What the request reported so far, replayed to a sweep that joins late.
  bool _titleMatched = false;
  SweepReason? _miss;
  void Function()? _onTitleMatch;
  void Function(SweepReason)? _onMiss;

  /// Young enough to be joined (see [PlaybackResolver.warmupLife]).
  bool get fresh =>
      DateTime.now().difference(at) < PlaybackResolver.warmupLife;

  /// Forwards the request's "title matched" note to the joined sweep.
  void noteTitleMatch() {
    _titleMatched = true;
    _onTitleMatch?.call();
  }

  /// Forwards the request's miss reason to the joined sweep.
  void noteMiss(SweepReason reason) {
    _miss = reason;
    _onMiss?.call(reason);
  }

  /// Hands the joined sweep's bookkeeping to this warm-up: what already
  /// happened is replayed now, what happens later is forwarded.
  void attach({
    required void Function() onTitleMatch,
    required void Function(SweepReason) onMiss,
  }) {
    if (_titleMatched) onTitleMatch();
    final miss = _miss;
    if (miss != null) onMiss(miss);
    _onTitleMatch = onTitleMatch;
    _onMiss = onMiss;
  }
}
