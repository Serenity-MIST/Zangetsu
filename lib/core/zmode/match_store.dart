import 'package:hive/hive.dart';

import '../hive/safe_box.dart';
import 'zmode_ids.dart';

/// Which source show a metadata title plays through.
class SourceMatch {
  const SourceMatch({
    required this.sourceId,
    required this.showUrl,
    required this.showId,
    required this.showTitle,
    required this.pinned,
  });

  final String sourceId;
  final String showUrl;
  final String showId;
  final String showTitle;

  /// Set by the user through "Wrong title?". A pinned match is never replaced
  /// by a guess.
  final bool pinned;

  Map<String, dynamic> toMap() => {
    'sourceId': sourceId,
    'showUrl': showUrl,
    'showId': showId,
    'showTitle': showTitle,
    'pinned': pinned,
  };

  static SourceMatch? fromMap(dynamic m) {
    if (m is! Map) return null;
    final sourceId = m['sourceId'], showUrl = m['showUrl'];
    if (sourceId is! String || showUrl is! String) return null;
    return SourceMatch(
      sourceId: sourceId,
      showUrl: showUrl,
      showId: m['showId'] is String ? m['showId'] as String : '',
      showTitle: m['showTitle'] is String ? m['showTitle'] as String : '',
      pinned: m['pinned'] == true,
    );
  }
}

/// Per-title, per-source matches, plus which source is currently selected for
/// each title. One Hive box:
///  - a match: `'${c.key}@$sourceId'` → [SourceMatch.toMap]
///
/// Which source PLAYS a title is answered from these entries: a pinned match
/// is the user's choice for that title (see [pinnedFor]), and only when there
/// is none does the kind-wide default in [ZSourcePrefs] decide. Old `sel:`
/// entries are simply never read again, the same way the pre-per-source
/// scheme's were.
///
/// The `@`/`sel:` prefixes can never collide with each other or with a plain
/// `c.key` — so an entry written by the old (pre-per-source) scheme, keyed by
/// bare `c.key`, is simply never looked up again under this one. It re-matches
/// on next open instead of migrating; no code reads that orphaned key.
///
/// Failed searches are not remembered: every episode tap / resolve may ask
/// sources again. Successful matches ([save] / [pin] / [bestFor]) still win
/// auto-resolve so we don't re-search a title we already matched.
class MatchStore {
  MatchStore._(this._box);
  final Box<Map> _box;

  static const String boxName = 'zmode_matches';

  static Future<MatchStore> open() async =>
      MatchStore._(await openBoxSafely<Map>(boxName));

  String _key(ZCanonical c, String sourceId) => '${c.key}@$sourceId';

  SourceMatch? get(ZCanonical c, String sourceId) {
    var m = SourceMatch.fromMap(_box.get(_key(c, sourceId)));
    if (m == null &&
        (sourceId.startsWith('ani:') || sourceId.startsWith('mihon:'))) {
      m = SourceMatch.fromMap(
        _box.get(_key(c, sourceId.substring(sourceId.indexOf(':') + 1))),
      );
    }
    if (m == null) return null;
    // The key owns the provider: old extension results sometimes stored only
    // the Android numeric id in their payload.
    return SourceMatch(
      sourceId: sourceId,
      showUrl: m.showUrl,
      showId: m.showId,
      showTitle: m.showTitle,
      pinned: m.pinned,
    );
  }

  /// Restores legacy extension ID namespaces while retaining match/pin data.
  SourceMatch? _repairMatch(ZCanonical c, SourceMatch? m) {
    if (m == null || !RegExp(r'^-?\d+$').hasMatch(m.sourceId)) return m;
    return SourceMatch(
      sourceId: '${c.kind == ZKind.manga ? 'mihon' : 'ani'}:${m.sourceId}',
      showUrl: m.showUrl,
      showId: m.showId,
      showTitle: m.showTitle,
      pinned: m.pinned,
    );
  }

  /// A guess for [m.sourceId]. Does nothing if that source is already pinned
  /// for this title.
  Future<void> save(ZCanonical c, SourceMatch m) async {
    if (get(c, m.sourceId)?.pinned == true) return;
    await _box.put(_key(c, m.sourceId), m.toMap());
  }

  /// The user's choice for [m.sourceId]. Always wins for that source, and is
  /// the title's source from now on.
  ///
  /// Any pin on a different source is demoted to a plain guess first: a title
  /// has one chosen source, and leaving two pinned would make [pinnedFor]
  /// answer whichever the box listed first.
  Future<void> pin(ZCanonical c, SourceMatch m) async {
    await unpinAll(c, except: m.sourceId);
    await _box.put(
      _key(c, m.sourceId),
      SourceMatch(
        sourceId: m.sourceId,
        showUrl: m.showUrl,
        showId: m.showId,
        showTitle: m.showTitle,
        pinned: true,
      ).toMap(),
    );
  }

  /// Demote every pin on this title to a plain guess, so the kind's default
  /// decides again. [except] keeps one source's pin, which is how [pin] makes
  /// a new choice exclusive.
  ///
  /// Demoted rather than deleted: the match itself is still a perfectly good
  /// remembered result for that source, it just is not the user's choice any
  /// more.
  Future<void> unpinAll(ZCanonical c, {String? except}) async {
    final prefix = '${c.key}@';
    for (final k in _box.keys.toList()) {
      if (k is! String || !k.startsWith(prefix)) continue;
      if (except != null && k == _key(c, except)) continue;
      final m = _repairMatch(c, SourceMatch.fromMap(_box.get(k)));
      if (m == null || !m.pinned) continue;
      await _box.put(k, {...m.toMap(), 'pinned': false});
    }
  }

  /// The source the user chose for THIS title, whichever source that is, or
  /// null when they never chose one.
  ///
  /// A pin is stored per source ([_key]), so reading it back means scanning the
  /// title's own keys rather than guessing which source it might be on. Cheap:
  /// the prefix ends in `@`, and no other title's key can start with
  /// `'${c.key}@'` because the character after a key is either `@` or nothing.
  SourceMatch? pinnedFor(ZCanonical c) {
    final prefix = '${c.key}@';
    for (final k in _box.keys) {
      if (k is! String || !k.startsWith(prefix)) continue;
      final m = _repairMatch(c, SourceMatch.fromMap(_box.get(k)));
      if (m != null && m.pinned) return m;
    }
    return null;
  }

  /// The best remembered match for this title, for UI that asks "where does
  /// this live" rather than "what will play it": a pin first, then whatever
  /// last played it, then any source that has matched it at all.
  ///
  /// [SourceMatcher.saved] answers the narrower question — a pin, else the
  /// kind default — and returns null for an AUTO-resolved title, which is the
  /// common case: Auto Resolve found a source, the user never pinned it and
  /// may not have played it yet, and the match IS in this box the whole time.
  ///
  /// One pass over the title's own keys, same cheap prefix scan as
  /// [pinnedFor].
  SourceMatch? bestFor(
    ZCanonical c, {
    bool Function(String sourceId)? available,
  }) {
    final prefix = '${c.key}@';
    final last = lastPlayed(c);
    SourceMatch? played;
    SourceMatch? any;
    for (final k in _box.keys) {
      if (k is! String || !k.startsWith(prefix)) continue;
      final m = _repairMatch(c, SourceMatch.fromMap(_box.get(k)));
      // Current UI/requests can ignore uninstalled providers without deleting
      // their historical matches or pins, which remain useful after reinstall.
      if (m == null || (available != null && !available(m.sourceId))) continue;
      if (m.pinned) return m;
      if (last != null && m.sourceId == last) played ??= m;
      any ??= m;
    }
    return played ?? any;
  }

  Future<void> forget(ZCanonical c, String sourceId) =>
      _box.delete(_key(c, sourceId));

  /// Every raw match entry of one title (all sources), keyed by box key.
  /// Taken before a "Wrong title?" pick so its Undo can put the title back
  /// exactly as it was: [pin] demotes the previous choice, and a plain
  /// re-pin could not tell a demoted guess from one that never existed.
  Map<String, Map> snapshot(ZCanonical c) {
    final prefix = '${c.key}@';
    return {
      for (final k in _box.keys)
        if (k is String && k.startsWith(prefix))
          if (_box.get(k) case final Map m) k: Map.of(m),
    };
  }

  /// Puts a title's entries back to a [snapshot]: entries added since are
  /// deleted and every saved entry is written back unchanged (pinned flag
  /// included). Other titles are not touched.
  Future<void> restore(ZCanonical c, Map<String, Map> saved) async {
    final prefix = '${c.key}@';
    for (final k in _box.keys.toList()) {
      if (k is String && k.startsWith(prefix) && !saved.containsKey(k)) {
        await _box.delete(k);
      }
    }
    for (final e in saved.entries) {
      await _box.put(e.key, e.value);
    }
  }

  static const String _labelPrefix = 'label:';

  /// The metadata title's own name, remembered when the user fixes a match by
  /// hand so the Manual matches page can say WHICH title a pin belongs to
  /// (the match itself only knows the source's show name). Separate prefix,
  /// so it never collides with match keys or the `last:` entries.
  Future<void> rememberTitle(ZCanonical c, String title) async {
    if (title.trim().isEmpty) return;
    await _box.put('$_labelPrefix${c.key}', {'title': title.trim()});
  }

  /// The name stored by [rememberTitle], or null for pins made before it.
  String? titleFor(ZCanonical c) {
    final v = _box.get('$_labelPrefix${c.key}')?['title'];
    return v is String && v.isNotEmpty ? v : null;
  }

  /// Every hand-made (pinned) match in the store, for the Manual matches
  /// page. One title has at most one pin (see [pin]), so this is one row per
  /// fixed title. Pins left on uninstalled sources are included: the page is
  /// where the user tidies those up.
  List<({ZCanonical canonical, SourceMatch match})> pinnedMatches() {
    final out = <({ZCanonical canonical, SourceMatch match})>[];
    for (final k in _box.keys) {
      if (k is! String) continue;
      final c = canonicalFromKey(k);
      if (c == null) continue;
      final m = _repairMatch(c, SourceMatch.fromMap(_box.get(k)));
      if (m != null && m.pinned) out.add((canonical: c, match: m));
    }
    return out;
  }

  /// Reads the title back out of a match key (`'<kind>:<id>@<sourceId>'`).
  /// Null for the `last:` / `label:` entries and anything malformed.
  static ZCanonical? canonicalFromKey(String key) {
    final at = key.indexOf('@');
    if (at <= 0) return null;
    final head = key.substring(0, at);
    final colon = head.indexOf(':');
    if (colon <= 0) return null;
    final kind = ZKind.values
        .where((k) => k.name == head.substring(0, colon))
        .firstOrNull;
    final id = head.substring(colon + 1);
    if (kind == null || id.isEmpty) return null;
    return ZCanonical(kind, id);
  }

  /// Fires whenever the box changes, so the Manual matches page can refresh
  /// after an Undo or a reset made elsewhere.
  Stream<BoxEvent> watch() => _box.watch();

  static const String _lastPrefix = 'last:';

  String _lastKey(ZCanonical c) => '$_lastPrefix${c.key}';

  /// The source that last successfully played this title, if any.
  String? lastPlayed(ZCanonical c) {
    final v = _box.get(_lastKey(c))?['sourceId'];
    return v is String && v.isNotEmpty ? v : null;
  }

  Future<void> clearLastPlayed(ZCanonical c) => _box.delete(_lastKey(c));

  /// Remember which source served this title on the last successful play.
  Future<void> rememberLastPlayed(ZCanonical c, String sourceId) => _box.put(
    _lastKey(c),
    {'sourceId': sourceId, 'at': DateTime.now().millisecondsSinceEpoch},
  );
}
