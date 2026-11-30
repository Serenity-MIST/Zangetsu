/// Remembers which JS-provider hosts hit a Cloudflare challenge while a
/// solve was deliberately suppressed — see `_suppressCfSolve` in
/// `_JsHost._runCall`/`_onFetch` (provider_manager.dart), set for the
/// duration of a `search` call so a passive multi-source sweep never pops
/// the blocking WebView solver.
///
/// Z Mode matches a metadata title to a source BY searching it, so a
/// suppressed challenge makes that source return nothing and the matcher
/// silently drops it — nothing else records that the source would have
/// worked after a solve. Same shape as [NovelCloudflare]
/// (lib/core/lnreader/novel_cloudflare.dart): a provider swallows its own
/// failure (an empty result, not an exception), so the fact gets stashed
/// here for whoever renders the affected UI to pick up and act on.
///
/// In-memory only, on purpose: this is a transient signal, not a
/// preference. A stale "needs solving" flag would nag about a host that has
/// since started working, so it is never persisted to Hive.
class CfSolveNeeded {
  CfSolveNeeded._();

  // host -> (sourceId, challenge url). sourceId is best-effort — the JS
  // bootstrap tags every fetch with its provider's __src, but that's null
  // for a request made outside any loaded provider's namespace.
  static final Map<String, ({String? sourceId, String url})> _hosts = {};
  static int _revision = 0;
  static final Map<String, int> _sourceRevisions = {};

  /// Changes when this source reports a new challenge, even on an existing host.
  /// Callers compare before/after requests to distinguish current/stale flags.
  static int sourceRevision(String sourceId) => _sourceRevisions[sourceId] ?? 0;

  static void needsSolve(String host, String url, {String? sourceId}) {
    _hosts[host] = (sourceId: sourceId, url: url);
    if (sourceId != null) _sourceRevisions[sourceId] = ++_revision;
  }

  /// Clears the flag for [host] — call once a solve for it succeeds.
  static void clear(String host) => _hosts.remove(host);

  static bool hostFlagged(String host) => _hosts.containsKey(host);

  /// The challenge url recorded for [host], or null when it isn't flagged.
  /// Windows uses it to lift a flag only when the SAME page answers normally
  /// again (see desktop_cf_flag_recovery.dart).
  static String? urlForHost(String host) => _hosts[host]?.url;

  /// Identifies the transport that must receive this host's verified session.
  static String? sourceForHost(String host) => _hosts[host]?.sourceId;

  /// The flag also covers native extensions; its presence alone does not
  /// mean that the session belongs in ProviderManager's JavaScript cookie jar.
  static bool usesJsSolver(String host) {
    final sourceId = _hosts[host]?.sourceId;
    if (sourceId == null) return hostFlagged(host);
    return !['mihon:', 'ani:', 'cs:', 'lnr:'].any(sourceId.startsWith);
  }

  static bool sourceFlagged(String sourceId) =>
      _hosts.values.any((v) => v.sourceId == sourceId);

  /// The challenge url recorded for [sourceId], or null when it isn't flagged.
  static String? urlFor(String sourceId) {
    for (final v in _hosts.values) {
      if (v.sourceId == sourceId) return v.url;
    }
    return null;
  }

  /// Forgets every flag and revision, so tests start from a clean slate.
  /// Never called by the app: the flags are session state.
  static void debugReset() {
    _hosts.clear();
    _sourceRevisions.clear();
    _revision = 0;
  }

  /// The challenge url for the first of [sourceIds] that's flagged, or null.
  static String? urlForAny(Iterable<String> sourceIds) {
    for (final id in sourceIds) {
      final u = urlFor(id);
      if (u != null) return u;
    }
    return null;
  }
}
