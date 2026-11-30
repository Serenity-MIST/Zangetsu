import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/app_mode.dart';
import '../../core/desktop/desktop_dialogs.dart';
import '../../core/desktop/desktop_undo_toast.dart';
import '../../core/mode/content_mode.dart';
import '../../core/mode/content_mode_cubit.dart';
import '../../core/di/injector.dart';
import '../../core/playback/source_health_store.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_text.dart';
import '../../core/tv/tv_focusable.dart';
import '../../core/tv/tv_list_focusable.dart';
import '../../core/ui/settings_widgets.dart';
import '../../core/ui/desktop_settings_surface.dart';
import 'desktop_source_priority_row.dart';
import '../../core/ui/source_switcher.dart' show categorizedSources;
import '../../core/zmode/source_order_prefs.dart';
import '../../core/zmode/source_score_store.dart';
import '../../core/zmode/zmode_ids.dart';
import '../../core/zmode/zmode_source_prefs.dart';
import '../../core/zmode/zmode_module.dart'
    show
        autoResolveExclusionsEnabled,
        excludedForSweep,
        priorityCandidates,
        sweepCandidates;
import 'desktop_settings_slider.dart';
import 'manual_matches_screen.dart';
import '../../l10n/l10n.dart';

/// Why a source sits where it does, in one short line.
///
/// Dead outranks a good history on purpose: 47 past plays do not help an
/// episode that will not load today, and a row still reading "played 47 times"
/// is what would keep a broken source at the top of the sweep.
String? reasonForSource({required int plays, required SourceHealth health}) {
  // Dead first: naming the actual fault is the one thing worth the line.
  if (health == SourceHealth.dead) return "hasn't worked recently";
  // A source nobody has played yet says NOTHING. On a fresh install that was
  // every row reading the same sentence — a wall of identical text carrying no
  // information, which buries the two or three rows that do state a fact.
  return plays == 0 ? null : 'played $plays times';
}

/// The saved pin list after a reorder: everything in [visible] down to
/// [placedAt] is pinned, and pins on sources NOT in [visible] (filtered out of
/// this pool by language, kind or because the runtime is not loaded) are kept.
///
/// Hidden pins keep their old place relative to the visible pin they followed
/// instead of being appended after every visible one — appending demoted
/// them a little further on every edit. One with no visible pin ahead of it
/// stays at the front; one anchored to a source that is no longer pinned
/// goes to the end.
///
/// [keepPinned]: also keep every visible source that was already pinned (the
/// pinned prefix extends down to the lowest of them), so moving one row to
/// the top never silently unpins the others. Used by the Windows page, whose
/// rows show a Pinned badge; phone and TV keep the original rule.
List<String> sourcePinsAfterReorder({
  required List<String> visible,
  required List<String> previous,
  required int placedAt,
  bool keepPinned = false,
}) {
  final visibleSet = visible.toSet();
  var through = placedAt;
  if (keepPinned) {
    for (var i = 0; i < visible.length; i++) {
      if (i > through && previous.contains(visible[i])) through = i;
    }
  }
  final prefix = visible.take(through + 1).toList();
  // Hidden pins grouped by the visible id they followed in [previous]; null
  // collects the ones that had no visible id ahead of them.
  final after = <String?, List<String>>{};
  String? anchor;
  for (final id in previous) {
    if (visibleSet.contains(id)) {
      anchor = id;
    } else {
      (after[anchor] ??= []).add(id);
    }
  }
  final prefixSet = prefix.toSet();
  return [
    ...?after.remove(null),
    for (final id in prefix) ...[id, ...?after.remove(id)],
    // Anchors that are no longer pinned: their hidden followers go last.
    for (final entry in after.entries)
      if (!prefixSet.contains(entry.key)) ...entry.value,
  ];
}

/// Reorder installed sources per content type. Auto Resolve (the default —
/// see `SourceMatcher`) sweeps sources in this order for every title that
/// hasn't been pinned to one by hand. Anime and Movies/TV get separate
/// orders: the same pool of sources serves both, but a source that's great
/// for one can return nothing for the other.
class SourcePriorityScreen extends StatefulWidget {
  const SourcePriorityScreen({super.key});

  @override
  State<SourcePriorityScreen> createState() => _SourcePriorityScreenState();
}

class _SourcePriorityScreenState extends State<SourcePriorityScreen> {
  SourceOrderPrefs get _prefs => sl<SourceOrderPrefs>();

  bool get _isTv => sl.isRegistered<AppMode>() && sl<AppMode>().isTv;

  // One list. Anime and Movies/TV share the same installed pool, so two
  // orders of the same sources was twice the list to keep straight for a
  // distinction most people don't draw.
  late ZKind _kind = _initialKind();
  late List<({String id, String name})> _sources = _ordered(_kind);
  late int _cap = _prefs.cap(_kind);

  /// Open the reading bucket already selected in the dock. Video can then be
  /// narrowed to Movies/TV, using exactly the resolver's eligible source pool.
  ZKind _initialKind() => sl.isRegistered<ContentModeCubit>()
      ? switch (sl<ContentModeCubit>().state) {
          ContentMode.manga => ZKind.manga,
          ContentMode.novel => ZKind.novel,
          ContentMode.anime => ZKind.anime,
        }
      : ZKind.anime;

  /// What Auto Resolve actually sweeps, in the order it walks them, plus (on
  /// Windows) the rows switched off for it so their switch can be turned back
  /// on.
  ///
  /// This is [priorityCandidates] — the list [sweepCandidates] is filtered
  /// from — rather than a second implementation that agrees with it by
  /// inspection. The screen marks sources inside the current cap as tried;
  /// ranking a wider pool here (one that still holds sources the language
  /// filter narrows out, and on TV sources whose runtime was never loaded)
  /// made that claim false for anyone with a language filter set. One
  /// function, one answer.
  List<({String id, String name})> _ordered(ZKind kind) =>
      priorityCandidates(kind);

  /// True once the user has pinned at least one source by dragging it.
  ///
  /// NOT a mode: pinned sources sit on top and everything below them stays
  /// auto-ranked. It only decides whether there is anything to undo.
  bool get _hasPins => _prefs.get(_kind).isNotEmpty;

  /// Ids of the sources the user placed by hand in the current list (they
  /// get the Pinned badge on Windows).
  Set<String> get _pinnedIds => _prefs.get(_kind).toSet();

  /// Sources the sweep skips for the current list (empty off Windows, where
  /// the switch is not offered — see [excludedForSweep]).
  Set<String> get _skipped => excludedForSweep(_kind);

  /// Position of each id among the sources Auto Resolve really walks —
  /// [sweepCandidates] order — so "tried" and the cut line skip the rows
  /// that are switched off.
  Map<String, int> get _sweepRank {
    final skipped = _skipped;
    final out = <String, int>{};
    for (final s in _sources) {
      if (!skipped.contains(s.id)) out[s.id] = out.length;
    }
    return out;
  }

  /// The Windows-only controls on this page (try-first preferred source
  /// picker, Use in Auto Resolve switch, Unpin all confirmation, keyboard
  /// moves). Phone and TV keep the existing screen.
  bool get _windows => defaultTargetPlatform == TargetPlatform.windows;

  void _refresh(ZKind kind) => setState(() {
    _kind = kind;
    _sources = _ordered(kind);
    _cap = _prefs.cap(kind);
  });

  /// A one-word verdict from the health store, when it has one worth showing.
  /// Silent for a healthy source: a row of green "ok" labels is noise, and the
  /// point of putting health here is to make the two or three worth moving
  /// stand out.
  /// id → (ecosystem-prefixed label, repo), the same two pieces the source
  /// picker and the "where to watch" list show.
  ///
  /// The bare display name is not enough to order a list by: "AniKoto" (a
  /// Zangetsu provider) and "Anikage" (a CloudStream plugin) read as the same
  /// word, and several repos ship a source of the same name — so you cannot
  /// tell which one you are moving. Built once; [categorizedSources] walks
  /// every installed manager and is not something to do per row.
  late final Map<String, ({String label, String? repo})> _tags = _readTags();

  Map<String, ({String label, String? repo})> _readTags() {
    final out = <String, ({String label, String? repo})>{};
    // Best-effort: a missing tag must never stop the screen from working.
    try {
      final b = categorizedSources();
      for (final r in [
        ...b.anime,
        ...b.movies,
        ...b.nsfw,
        ...b.manga,
        ...b.novel,
      ]) {
        out[r.id] = (
          label: r.label,
          repo: (r.repo?.isNotEmpty ?? false) ? r.repo : null,
        );
      }
    } catch (_) {
      /* tags are cosmetic */
    }
    return out;
  }

  /// The name to show for [s] — the picker's label when we have it, so the
  /// two screens call the same source the same thing.
  String _labelFor(({String id, String name}) s) =>
      _tags[s.id]?.label ?? s.name;

  Widget _nameAndRepo(
    ({String id, String name}) s, {
    required Color color,
    String? reason,
  }) {
    final repo = _tags[s.id]?.repo;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          _labelFor(s),
          style: AppText.body.copyWith(color: color, fontSize: 14.5),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        if (repo != null) ...[
          const SizedBox(height: 2),
          Text(
            repo,
            style: AppText.caption.copyWith(
              color: AppColors.textTertiary,
              fontSize: 11,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
        if (reason != null) ...[
          const SizedBox(height: 2),
          Text(
            reason,
            style: AppText.caption.copyWith(
              color: AppColors.textTertiary,
              fontSize: 11,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ],
    );
  }

  /// Why this source is where it is. The thing the old screen could not say,
  /// and the reason nobody knew which ten to keep.
  String? _reasonFor(String id) => reasonForSource(
    plays: sl<SourceScoreStore>().plays(id),
    health: sl<SourceHealthStore>().statusOf(id),
  );

  // Same two colours the Source Health screen uses, so a source reads the
  // same in both places.
  static const Color _red = Color(0xFFE05A47);
  static const Color _amber = Color(0xFFE0A33A);

  ({String label, Color color})? _health(String id) {
    if (!sl.isRegistered<SourceHealthStore>()) return null;
    final r = sl<SourceHealthStore>().recordOf(id);
    if (r == null) return null;
    return switch (sl<SourceHealthStore>().statusOf(id)) {
      SourceHealth.dead => (label: r.reason, color: _red),
      SourceHealth.slow => (label: 'slow', color: _amber),
      SourceHealth.ok => null,
    };
  }

  /// Pin everything down to [placedAt], and leave the rest auto-ranked.
  ///
  /// Saving the WHOLE list would pin all of it, which is what made one drag
  /// switch the entire screen to manual and stop ranking anything. Dropping a
  /// source at position N says "it goes after these N" — so those N are pinned
  /// with it, and everything below stays the app's to sort.
  Future<void> _save(
    ZKind kind,
    List<({String id, String name})> list, {
    required int placedAt,
  }) => _prefs.set(
    kind,
    sourcePinsAfterReorder(
      visible: [for (final source in list) source.id],
      previous: _prefs.get(kind),
      placedAt: placedAt,
      // The Windows rows show which sources are pinned, so a move there must
      // not quietly take the badge off the others.
      keepPinned: _windows,
    ),
  );

  void _reorder(ZKind kind, int oldIndex, int newIndex) {
    final list = _sources;
    setState(() {
      final item = list.removeAt(oldIndex);
      list.insert(newIndex, item);
    });
    _save(kind, list, placedAt: newIndex);
  }

  /// D-pad path: move one row up/down by exactly one slot. No off-by-one
  /// fixup needed (unlike drag reordering) since the move is always ±1.
  void _move(ZKind kind, int index, int delta) {
    final list = _sources;
    final target = index + delta;
    if (target < 0 || target >= list.length) return;
    setState(() {
      final item = list.removeAt(index);
      list.insert(target, item);
    });
    // Moving DOWN one slot places this row at `target`; moving UP places it
    // there too, but the row it swapped with now sits at `index` and is
    // equally placed, so pin through whichever is lower down the list.
    _save(kind, list, placedAt: target > index ? target : index);
  }

  /// Move to top / Move to bottom (right-click menu, Alt+Home / Alt+End).
  void _moveTo(ZKind kind, int index, int target) {
    final list = _sources;
    if (target < 0 || target >= list.length || target == index) return;
    setState(() {
      final item = list.removeAt(index);
      list.insert(target, item);
    });
    // Same rule as a drag: the row is pinned where it was dropped, together
    // with everything above it (and, on Windows, every row already pinned).
    _save(kind, list, placedAt: target);
  }

  /// Unpin one row: it leaves the saved order and goes back to being ranked
  /// by what has worked. The other pins stay as they are.
  Future<void> _unpin(ZKind kind, String id) async {
    await _prefs.set(kind, [
      for (final pinned in _prefs.get(kind))
        if (pinned != id) pinned,
    ]);
    if (!mounted) return;
    _refresh(kind);
  }

  /// The row's "Use in Auto Resolve" switch. Off: the sweep skips it, but it
  /// stays installed and can still be picked for a title by hand.
  Future<void> _setUsedByAutoResolve(ZKind kind, String id, bool on) async {
    await (on ? _prefs.include(kind, id) : _prefs.exclude(kind, id));
    if (!mounted) return;
    _refresh(kind);
  }

  /// Hand ranking back to the app.
  ///
  /// Clears the saved ORDER only. Which sources are switched off is a separate
  /// decision and stays put: someone who turned off three sources they never
  /// want tried has not asked for those back just because they want the
  /// remaining ones ranked automatically again.
  ///
  /// On the desktop page it asks first (one click used to wipe a hand-made
  /// order) and then offers Undo, which puts the exact pins back.
  Future<void> _reset(ZKind kind) async {
    final desktop = _windows && DesktopSettingsScope.contains(context);
    final before = _prefs.get(kind);
    if (desktop) {
      final pinned = before.length;
      final ok = await showDesktopConfirm(
        context,
        title: context.l10n.unpinAllSourcesQuestion,
        message: context.l10n.unpinAllSourcesMessage(pinned),
        confirmLabel: context.l10n.unpinAll,
        destructive: true,
      );
      if (!ok || !mounted) return;
    }
    await _prefs.clear(kind);
    if (!mounted) return;
    _refresh(kind);
    if (desktop && before.isNotEmpty) {
      showUndoToast(
        context,
        message: context.l10n.unpinnedAllSources,
        onUndo: () async {
          await _prefs.set(kind, before);
          if (mounted && _kind == kind) _refresh(kind);
        },
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: settingsPageBackground(context),
      appBar: settingsAppBar('Source Priority'),
      // No horizontal padding here on purpose: SettingsCard carries its own
      // 16px margin, so anything given an inset by this ListView ends up 12px
      // further in than the cards and the whole screen looks ragged.
      body: DesktopSettingsScope.contains(context)
          ? _desktopBody()
          : ListView(
              padding: const EdgeInsets.fromLTRB(0, 10, 0, 36),
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                  child: DropdownButtonFormField<ZKind>(
                    key: const ValueKey('source-priority-kind'),
                    initialValue: _kind,
                    decoration: const InputDecoration(labelText: 'Media'),
                    items: const [
                      DropdownMenuItem(
                        value: ZKind.anime,
                        child: Text('Anime'),
                      ),
                      DropdownMenuItem(
                        value: ZKind.movie,
                        child: Text('Movies / TV'),
                      ),
                      DropdownMenuItem(
                        value: ZKind.manga,
                        child: Text('Manga'),
                      ),
                      DropdownMenuItem(
                        value: ZKind.novel,
                        child: Text('Novels'),
                      ),
                    ],
                    onChanged: (kind) {
                      if (kind != null) _refresh(kind);
                    },
                  ),
                ),
                _capControl(_kind),
                _section(_kind, _sources),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
                  child: Text(
                    'Drag a source to keep it where you put it. Everything else is '
                    'sorted by what has actually worked for you. A title pinned from '
                    'its own Detail screen ignores this list.',
                    style: AppText.caption.copyWith(
                      color: AppColors.textTertiary,
                    ),
                  ),
                ),
                if (_hasPins)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 6, 0, 0),
                    child: Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: _resetButton(_kind),
                    ),
                  ),
              ],
            ),
    );
  }

  /// Desktop settings retain the same resolver pool and state handlers, with
  /// a wrapping media toolbar and explicit ordering instructions.
  Widget _desktopBody() => ListView(
    padding: const EdgeInsets.fromLTRB(0, 16, 0, 32),
    children: [
      GraphiteSettingsPanel(
        children: [
          Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Media', style: AppText.body),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final (kind, label) in const [
                      (ZKind.anime, 'Anime'),
                      (ZKind.movie, 'Movies / TV'),
                      (ZKind.manga, 'Manga'),
                      (ZKind.novel, 'Novels'),
                    ])
                      ChoiceChip(
                        label: Text(label),
                        selected: _kind == kind,
                        onSelected: (_) => _refresh(kind),
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                Text(
                  _windows
                      // Windows adds keyboard moves and the right-click menu.
                      ? context.l10n.sourcePriorityWindowsHelp
                      : 'Drag a handle or use Move up / Move down. Pinned sources stay '
                            'ahead of the automatic ranking.',
                  style: AppText.caption,
                ),
                if (_hasPins) ...[
                  const SizedBox(height: 8),
                  _resetButton(_kind),
                ],
              ],
            ),
          ),
        ],
      ),
      const SizedBox(height: 16),
      _preferredSourceCard(_kind),
      const SizedBox(height: 16),
      if (_windows) ...[_manualMatchesRow(), const SizedBox(height: 16)],
      _capControl(_kind),
      _section(_kind, _sources),
      _desktopColumn(
        Padding(
          padding: const EdgeInsets.fromLTRB(22, 16, 22, 0),
          child: Text(
            'A source chosen on a title’s details page overrides this order.',
            style: AppText.caption,
          ),
        ),
      ),
    ],
  );

  /// The preferred source for [kind]: every title of that kind plays from it
  /// first (a title's own choice still wins), or Auto Resolve walks the order
  /// below. Anime has its own pick, separate from Movies / TV, so an anime
  /// source and a movie source that also carries anime no longer fight.
  ///
  /// On Windows the preferred source is "try first": a title it does not have
  /// still falls back to Auto Resolve (see SourceMatcher.preferredIsTryFirst),
  /// and it is chosen from a searchable list instead of a plain dropdown of
  /// every installed source.
  Widget _preferredSourceCard(ZKind kind) {
    final prefs = sl.isRegistered<ZSourcePrefs>() ? sl<ZSourcePrefs>() : null;
    if (prefs == null) return const SizedBox.shrink();
    final current = prefs.get(kind);
    final known = _sources.any((s) => s.id == current);
    if (_windows) {
      return _preferredSourcePicker(kind, prefs, known ? current : null);
    }
    final label = switch (kind) {
      ZKind.anime => 'Preferred source for anime',
      ZKind.manga => 'Preferred source for manga',
      ZKind.novel => 'Preferred source for novels',
      _ => 'Preferred source for movies and TV',
    };
    return GraphiteSettingsPanel(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: AppText.body),
                    const SizedBox(height: 4),
                    Text(
                      'Titles open from this source first. Auto Resolve tries '
                      'the sources below in order instead.',
                      style: AppText.caption,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 16),
              DropdownButton<String>(
                key: ValueKey('preferred-source-${kind.name}'),
                // A pick that is no longer installed reads as Auto Resolve,
                // which is also what the resolver falls back to.
                value: known ? current : '',
                underline: const SizedBox.shrink(),
                borderRadius: BorderRadius.circular(10),
                items: [
                  const DropdownMenuItem(
                    value: '',
                    child: Text('Auto Resolve'),
                  ),
                  for (final s in _sources)
                    DropdownMenuItem(
                      value: s.id,
                      child: Text(_tags[s.id]?.label ?? s.name),
                    ),
                ],
                onChanged: (id) async {
                  if (id == null) return;
                  if (id.isEmpty) {
                    await prefs.clear(kind);
                  } else {
                    await prefs.set(kind, id);
                  }
                  if (mounted) setState(() {});
                },
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// Windows: the preferred source as one settings row that opens a
  /// searchable picker. [current] is null for Auto Resolve (nothing set, or
  /// the pick is no longer installed — which is also what the resolver does).
  Widget _preferredSourcePicker(
    ZKind kind,
    ZSourcePrefs prefs,
    String? current,
  ) {
    final title = switch (kind) {
      ZKind.anime => context.l10n.preferredSourceAnime,
      ZKind.manga => context.l10n.preferredSourceManga,
      ZKind.novel => context.l10n.preferredSourceNovels,
      _ => context.l10n.preferredSourceMoviesTv,
    };
    final currentLabel = current == null
        ? context.l10n.autoResolve
        : _tags[current]?.label ??
              _sources.firstWhere((s) => s.id == current).name;
    Future<void> pick() async {
      final chosen = await showDesktopChoiceDialog<String>(
        context,
        title: title,
        description: context.l10n.preferredSourceDescription,
        options: [
          ('', context.l10n.autoResolve),
          for (final s in _sources) (s.id, _labelFor(s)),
        ],
        optionSubtitles: {
          '': context.l10n.noPreferredSource,
          for (final s in _sources) s.id: ?_tags[s.id]?.repo,
        },
        current: current ?? '',
        searchable: true,
        searchHint: context.l10n.searchSources,
      );
      if (chosen == null || chosen == (current ?? '')) return;
      if (chosen.isEmpty) {
        await prefs.clear(kind);
      } else {
        await prefs.set(kind, chosen);
      }
      if (mounted) _refresh(kind);
    }

    return GraphiteSettingsPanel(
      children: [
        GraphiteSettingsControl(
          key: ValueKey('preferred-source-${kind.name}'),
          icon: Icons.star_outline_rounded,
          title: title,
          subtitle: context.l10n.preferredSourceSubtitle,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 220),
                child: Text(
                  currentLabel,
                  style: AppText.caption.copyWith(
                    color: AppColors.textSecondary,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 6),
              Icon(
                Icons.unfold_more_rounded,
                size: 18,
                color: AppColors.textTertiary,
              ),
            ],
          ),
          onTap: pick,
        ),
      ],
    );
  }

  /// Windows: the way into the list of titles matched by hand with
  /// "Wrong title?" (search, Reset to Auto, open source page).
  Widget _manualMatchesRow() => GraphiteSettingsPanel(
    children: [
      GraphiteSettingsControl(
        key: const ValueKey('source-priority-manual-matches'),
        icon: Icons.link_rounded,
        title: context.l10n.manualMatches,
        subtitle: context.l10n.manualMatchesRowSubtitle,
        trailing: Icon(
          Icons.chevron_right_rounded,
          color: AppColors.textTertiary,
        ),
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => const ManualMatchesScreen()),
        ),
      ),
    ],
  );

  /// How many sources the sweep may try, and the one sentence explaining what
  /// that costs. The number is the whole setting — everything below it is just
  /// which sources, in what order.
  Widget _capControl(ZKind kind) => DesktopSettingsScope.contains(context)
      ? _desktopCapControl(kind)
      : _phoneCapControl(kind);

  /// Windows settings: the shared slider row (count, unit and default in the
  /// subtitle). Saves once on release instead of on every tick.
  Widget _desktopCapControl(ZKind kind) => GraphiteSettingsPanel(
    children: [
      DesktopSettingsSlider(
        key: const ValueKey('source-priority-cap'),
        sliderKey: const ValueKey('source-priority-cap-slider'),
        icon: Icons.format_list_numbered_rounded,
        title: 'Sources to try',
        value: _cap.toDouble(),
        min: SourceOrderPrefs.minCap.toDouble(),
        max: kAutoResolveCap.toDouble(),
        divisions: kAutoResolveCap - SourceOrderPrefs.minCap,
        format: (v) => '${v.round()}',
        unit: (v) => context.l10n.desktopSourcesUnit(v.round()),
        defaultValue: kAutoResolveDefaultCap.toDouble(),
        description:
            'Auto Resolve tries them in order and stops at the first one '
            'that has the title. Fewer means Play starts sooner when nothing '
            'has it.',
        onChangeEnd: (v) => _setCap(kind, v.round()),
      ),
    ],
  );

  Widget _phoneCapControl(ZKind kind) => SettingsCard(
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 12, 0),
        child: Row(
          children: [
            Expanded(
              child: Text.rich(
                TextSpan(
                  children: [
                    const TextSpan(text: 'Try the top '),
                    TextSpan(
                      text: '$_cap',
                      style: AppText.body.copyWith(
                        color: AppColors.accent,
                        fontWeight: FontWeight.w700,
                        fontSize: 16,
                      ),
                    ),
                    TextSpan(text: _cap == 1 ? ' source' : ' sources'),
                  ],
                ),
                style: AppText.body.copyWith(color: AppColors.textPrimary),
              ),
            ),
            if (_isTv) ...[
              _iconButton(
                icon: Icons.remove_rounded,
                semanticLabel: 'Try fewer sources',
                onTap: () => _setCap(kind, _cap - 1),
              ),
              _iconButton(
                icon: Icons.add_rounded,
                semanticLabel: 'Try more sources',
                onTap: () => _setCap(kind, _cap + 1),
              ),
            ],
          ],
        ),
      ),
      if (!_isTv)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 0),
          child: Row(
            children: [
              // The ends of the range, said once, so nobody has to drag to
              // the edges to discover what they are.
              _sliderEnd('${SourceOrderPrefs.minCap}'),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 16,
                    ),
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 8,
                    ),
                    activeTickMarkColor: Colors.transparent,
                    inactiveTickMarkColor: Colors.transparent,
                  ),
                  child: Slider(
                    value: _cap.toDouble(),
                    min: SourceOrderPrefs.minCap.toDouble(),
                    max: kAutoResolveCap.toDouble(),
                    divisions: kAutoResolveCap - SourceOrderPrefs.minCap,
                    onChanged: (v) => _setCap(kind, v.round()),
                  ),
                ),
              ),
              _sliderEnd('$kAutoResolveCap'),
            ],
          ),
        ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 2, 16, 14),
        child: Text(
          'Auto Resolve tries them in order and stops at the first one that '
          'has the title. Fewer means Play starts sooner when nothing has it.',
          style: AppText.caption.copyWith(color: AppColors.textTertiary),
        ),
      ),
    ],
  );

  Widget _sliderEnd(String n) => Text(
    n,
    style: AppText.caption.copyWith(
      color: AppColors.textTertiary,
      fontFeatures: const [FontFeature.tabularFigures()],
    ),
  );

  Future<void> _setCap(ZKind kind, int n) async {
    final next = n.clamp(SourceOrderPrefs.minCap, kAutoResolveCap);
    if (next == _cap) return;
    setState(() => _cap = next);
    await _prefs.setCap(kind, next);
  }

  /// TV gets the focus wrapper every other row on this screen already uses,
  /// with a plain label inside it — nesting a TextButton would put two tap
  /// handlers on one target and steal D-pad traversal, which is exactly what
  /// [SettingsTile] avoids by passing `onTap: null` under its focusable.
  Widget _resetButton(ZKind kind) {
    if (_isTv) {
      return TvListFocusable(
        onTap: () => _reset(kind),
        semanticLabel: 'Unpin all',
        child: ExcludeSemantics(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Text(
              'Unpin all',
              style: AppText.caption.copyWith(color: AppColors.textSecondary),
            ),
          ),
        ),
      );
    }
    return TextButton(
      onPressed: () => _reset(kind),
      child: const Text('Unpin all'),
    );
  }

  /// Same 16px gutter [SettingsCard] uses, so the tiles line up with the card
  /// above them instead of sitting 12px proud of it.
  Widget _listSurface(List<Widget> children) => _desktopColumn(
    Padding(
      padding: EdgeInsets.fromLTRB(
        DesktopSettingsScope.contains(context) ? 22 : 16,
        14,
        DesktopSettingsScope.contains(context) ? 22 : 16,
        0,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    ),
  );

  /// Windows settings: caps [child] at the shared settings content width and
  /// keeps it left-aligned, exactly as [GraphiteSettingsPanel] does, so the
  /// numbered rows and the footnote end on the same right edge as the cards
  /// above them. Off the desktop settings page [child] is returned unchanged.
  Widget _desktopColumn(Widget child) {
    if (!DesktopSettingsScope.contains(context)) return child;
    return Align(
      alignment: AlignmentDirectional.topStart,
      child: ConstrainedBox(
        // The 44 is the 22px gutter on each side every panel carries.
        constraints: const BoxConstraints(
          maxWidth: kDesktopSettingsContentMaxWidth + 44,
        ),
        child: SizedBox(width: double.infinity, child: child),
      ),
    );
  }

  Widget _section(ZKind kind, List<({String id, String name})> list) {
    if (list.isEmpty) {
      final empty = SettingsCard(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 18),
            child: Center(
              child: Text(
                'No sources installed',
                style: AppText.caption.copyWith(color: AppColors.textTertiary),
              ),
            ),
          ),
        ],
      );
      return _desktopColumn(empty);
    }
    // Read once per build rather than per row.
    final rank = _sweepRank;
    final pinned = _windows ? _pinnedIds : const <String>{};
    return _listSurface([
      if (_isTv)
        Column(
          children: [
            for (var i = 0; i < list.length; i++)
              _tvRow(kind, list[i], i, list.length),
          ],
        )
      else
        ReorderableListView(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          buildDefaultDragHandles: false,
          onReorderItem: (oldIndex, newIndex) =>
              _reorder(kind, oldIndex, newIndex),
          children: [
            for (var i = 0; i < list.length; i++)
              if (DesktopSettingsScope.contains(context))
                _desktopRow(kind, list, i, rank, pinned)
              else
                _row(kind, list[i], i),
          ],
        ),
    ]);
  }

  /// One desktop row. "Tried" and the cut line follow the row's place among
  /// the sources Auto Resolve really walks ([rank]), so a switched-off row
  /// neither counts toward the limit nor moves the line. The Windows extras
  /// (Pinned badge, Unpin, Move to top / bottom, Use in Auto Resolve) are
  /// only passed on Windows.
  Widget _desktopRow(
    ZKind kind,
    List<({String id, String name})> list,
    int i,
    Map<String, int> rank,
    Set<String> pinned,
  ) {
    final s = list[i];
    final at = rank[s.id];
    final tried = at != null && at < _cap;
    final rawOff = _windows && _prefs.excluded(kind).contains(s.id);
    return Column(
      key: ValueKey(s.id),
      children: [
        DesktopSourcePriorityRow(
          index: i,
          count: list.length,
          name: _labelFor(s),
          repo: _tags[s.id]?.repo,
          reason: _reasonFor(s.id),
          health: _health(s.id),
          tried: tried,
          onMoveUp: () => _move(kind, i, -1),
          onMoveDown: () => _move(kind, i, 1),
          pinned: pinned.contains(s.id),
          onUnpin: _windows ? () => _unpin(kind, s.id) : null,
          onMoveToTop: _windows ? () => _moveTo(kind, i, 0) : null,
          onMoveToBottom: _windows
              ? () => _moveTo(kind, i, list.length - 1)
              : null,
          // Shows the stored switch. (A switched-off source that is also the
          // preferred source is still tried — see excludedForSweep.)
          usedByAutoResolve: !rawOff,
          onUsedByAutoResolveChanged: autoResolveExclusionsEnabled
              ? (on) => _setUsedByAutoResolve(kind, s.id, on)
              : null,
        ),
        // Under the last row the sweep reaches (switched-off rows have no
        // rank, so they never carry the line).
        if (at != null && at == _cap - 1) _cutLine(),
      ],
    );
  }

  Widget _row(ZKind kind, ({String id, String name}) s, int index) {
    final health = _health(s.id);
    final tried = index < _cap;
    // The cut is drawn UNDER the last tried row rather than as its own list
    // entry: a divider child inside a ReorderableListView is itself draggable
    // and shifts every index after it. Hanging it off the row keeps the list
    // one flat reorderable range, which is what lets a drag start anywhere —
    // including from below the cut, which is the whole point.
    final atCut = index == _cap - 1;
    return Column(
      key: ValueKey(s.id),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Each row is its own rounded tile with a gap under it, rather than a
        // band in one slab. A reorderable list should look like things you can
        // pick up; run them together and there is nothing to suggest a row is
        // a movable object at all.
        Container(
          decoration: BoxDecoration(
            color: tried
                ? AppColors.settingsCard
                : Color.lerp(AppColors.bg, AppColors.settingsCard, 0.45),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: tried ? AppColors.hairline : Colors.transparent,
            ),
          ),
          padding: const EdgeInsets.fromLTRB(10, 7, 8, 7),
          child: Row(
            children: [
              // Number and handle read as one left gutter: the handle is what
              // you grab, the number is what you are moving it to.
              ReorderableDragStartListener(
                index: index,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(4, 6, 6, 6),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 18,
                        child: Text(
                          '${index + 1}',
                          textAlign: TextAlign.end,
                          style: AppText.caption.copyWith(
                            color: tried
                                ? AppColors.textSecondary
                                : AppColors.textTertiary,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Icon(
                        Icons.drag_indicator_rounded,
                        size: 18,
                        color: AppColors.textTertiary.withValues(alpha: 0.7),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 2),
              Expanded(
                child: Opacity(
                  opacity: tried ? 1 : 0.45,
                  child: _nameAndRepo(
                    s,
                    color: AppColors.textPrimary,
                    reason: _reasonFor(s.id),
                  ),
                ),
              ),
              if (health != null) _healthChip(health),
              const SizedBox(width: 8),
            ],
          ),
        ),
        SizedBox(height: atCut ? 0 : 8),
        if (atCut) _cutLine(),
      ],
    );
  }

  Widget _cutLine() => DesktopSettingsScope.contains(context)
      ? Padding(
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
          child: Text(
            'Auto Resolve stops here. Move a source above this line to include it.',
            textAlign: TextAlign.center,
            style: AppText.caption.copyWith(color: AppColors.accent),
          ),
        )
      : Padding(
          padding: const EdgeInsets.fromLTRB(2, 10, 2, 10),
          child: Row(
            children: [
              Expanded(
                child: Divider(
                  color: AppColors.accent.withValues(alpha: 0.35),
                  height: 1,
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text(
                  // Two things this line must not do. It must not imply these
                  // sources are broken (they are fine — just past the number set
                  // above), and it must not tell anyone to raise a number that is
                  // already at its maximum. Dragging one up works at every setting,
                  // so that is the action it names.
                  'Auto Resolve stops here · drag one up to use it',
                  style: AppText.caption.copyWith(
                    color: AppColors.accent.withValues(alpha: 0.9),
                    fontSize: 10.5,
                    letterSpacing: 0.3,
                  ),
                ),
              ),
              Expanded(
                child: Divider(
                  color: AppColors.accent.withValues(alpha: 0.35),
                  height: 1,
                ),
              ),
            ],
          ),
        );

  Widget _healthChip(({String label, Color color}) h) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
    decoration: BoxDecoration(
      color: h.color.withValues(alpha: 0.14),
      borderRadius: BorderRadius.circular(20),
    ),
    child: Text(
      h.label,
      style: AppText.caption.copyWith(color: h.color, fontSize: 11),
    ),
  );

  Widget _iconButton({
    required IconData icon,
    required String semanticLabel,
    required VoidCallback onTap,
  }) {
    final child = Padding(
      padding: const EdgeInsets.all(5),
      child: Icon(icon, size: 19, color: AppColors.textTertiary),
    );
    if (_isTv) {
      return TvFocusable(
        variant: TvFocusVariant.pill,
        scale: 1.0,
        semanticLabel: semanticLabel,
        onTap: onTap,
        child: child,
      );
    }
    return Semantics(
      button: true,
      label: semanticLabel,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: child,
      ),
    );
  }

  /// TV row: up/down arrows instead of a drag handle — dragging isn't
  /// D-pad-drivable, so this is the only way to reorder with a remote.
  Widget _tvRow(
    ZKind kind,
    ({String id, String name}) s,
    int index,
    int count,
  ) {
    // Same two signals the phone row carries. Without them the number at the
    // top of a TV screen is a setting with nothing on screen showing what it
    // did — which is the state this whole screen was rewritten to leave.
    final tried = index < _cap;
    final atCut = index == _cap - 1;
    return Column(
      key: ValueKey(s.id),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Row(
            children: [
              SizedBox(
                width: 22,
                child: Text(
                  '${index + 1}',
                  style: AppText.caption.copyWith(
                    color: tried
                        ? AppColors.textSecondary
                        : AppColors.textTertiary,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Opacity(
                  opacity: tried ? 1 : 0.45,
                  child: _nameAndRepo(
                    s,
                    color: AppColors.textPrimary,
                    reason: _reasonFor(s.id),
                  ),
                ),
              ),
              if (_health(s.id) case final h?) ...[
                _healthChip(h),
                const SizedBox(width: 4),
              ],
              _tvMoveButton(
                icon: Icons.keyboard_arrow_up_rounded,
                enabled: index > 0,
                semanticLabel: 'Move ${_labelFor(s)} up',
                onTap: () => _move(kind, index, -1),
              ),
              const SizedBox(width: 6),
              _tvMoveButton(
                icon: Icons.keyboard_arrow_down_rounded,
                enabled: index < count - 1,
                semanticLabel: 'Move ${_labelFor(s)} down',
                onTap: () => _move(kind, index, 1),
              ),
            ],
          ),
        ),
        if (atCut) _cutLine(),
      ],
    );
  }

  Widget _tvMoveButton({
    required IconData icon,
    required bool enabled,
    required String semanticLabel,
    required VoidCallback onTap,
  }) {
    return TvFocusable(
      variant: TvFocusVariant.pill,
      scale: 1.0,
      semanticLabel: semanticLabel,
      onTap: enabled ? onTap : () {},
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Icon(
          icon,
          size: 22,
          color: enabled ? AppColors.textPrimary : AppColors.textTertiary,
        ),
      ),
    );
  }
}
