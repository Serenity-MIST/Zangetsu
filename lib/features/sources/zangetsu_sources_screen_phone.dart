// Zangetsu sources — phone UI.
part of 'zangetsu_sources_screen.dart';

// ---------------------------------------------------------------------------
// Phone view
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Windows building blocks (only used inside DesktopSettingsScope)
// ---------------------------------------------------------------------------
//
// The Zangetsu page on Windows uses the same flat grouped list as the
// CloudStream and Aniyomi pages: a small uppercase header per repository
// ('BUILT-IN 3'), one rounded surface holding that group's rows, and small
// icon actions on the right of each row. Phone and TV never reach these.

/// The small header above one Windows group: a chevron, the group name in
/// uppercase, its row count and optional trailing icon actions (the
/// Repositories tab puts check-for-updates / update-all / remove there).
/// Tapping the name collapses or expands the group.
class _ZDesktopGroupHeader extends StatelessWidget {
  const _ZDesktopGroupHeader({
    this.toggleKey,
    required this.title,
    required this.count,
    required this.expanded,
    required this.onToggle,
    this.subtitle,
    this.subtitleAccent = false,
    this.actions = const [],
  });

  /// Key of the tappable name area (tests find the group by it).
  final Key? toggleKey;

  /// Repository (or 'Built-in') name; shown in uppercase.
  final String title;

  /// Rows in the group, shown after the name.
  final int count;

  /// Turns the chevron.
  final bool expanded;

  /// Collapses / expands the group.
  final VoidCallback onToggle;

  /// Optional short note after the count (e.g. '2 updates').
  final String? subtitle;

  /// Paints [subtitle] in the accent colour (an update is waiting).
  final bool subtitleAccent;

  /// Small icon buttons on the right.
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final style = AppText.overline.copyWith(color: AppColors.textTertiary);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 6),
      child: Row(
        children: [
          Expanded(
            child: InkWell(
              key: toggleKey,
              borderRadius: BorderRadius.circular(8),
              onTap: onToggle,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  children: [
                    AnimatedRotation(
                      turns: expanded ? 0 : -0.25,
                      duration: const Duration(milliseconds: 200),
                      child: const Icon(
                        Icons.expand_more,
                        color: AppColors.textTertiary,
                        size: 20,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        title.toUpperCase(),
                        style: style,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text('$count', style: style),
                    if (subtitle != null) ...[
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          subtitle!,
                          style: style.copyWith(
                            color: subtitleAccent ? AppColors.accent : null,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          ...actions,
        ],
      ),
    );
  }
}

/// One Windows group's rows on a single rounded surface, split by
/// hairlines: the same card the CloudStream and Aniyomi pages use.
class _ZDesktopGroupBody extends StatelessWidget {
  const _ZDesktopGroupBody({required this.children});

  /// The rows; a hairline goes between each pair.
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      color: AppColors.surface,
      borderRadius: BorderRadius.circular(14),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < children.length; i++) ...[
          if (i > 0)
            const Divider(
              height: 0.5,
              thickness: 0.5,
              color: AppColors.hairline,
            ),
          children[i],
        ],
      ],
    ),
  );
}

/// A small 36x36 icon action for a Windows row or group header (settings,
/// delete, install, check for updates...), so a row's actions stay compact
/// instead of the big labelled buttons the page used before.
Widget _zDesktopIconAction({
  Key? key,
  required IconData icon,
  required String tooltip,
  required VoidCallback? onPressed,
  Color? color,
}) => IconButton(
  key: key,
  tooltip: tooltip,
  icon: Icon(icon, size: 20),
  color: color ?? AppColors.textSecondary,
  onPressed: onPressed,
  visualDensity: VisualDensity.compact,
  padding: EdgeInsets.zero,
  constraints: const BoxConstraints.tightFor(width: 36, height: 36),
);

/// Logo for the source [id] from any repository manifest in [state], for
/// rows whose own manifest entry (or install-time snapshot) has none, so a
/// real icon shows wherever one is known instead of the letter tile.
String? _zLogoById(SourcesState state, String id) {
  for (final repo in state.repos) {
    for (final s in repo.sources) {
      if (s.id != id) continue;
      final url = ProviderReposRegistry.resolveLogoUrl(repo, s);
      if (url != null && url.isNotEmpty) return url;
    }
  }
  for (final e in state.installed) {
    if (e.name == id && e.logoUrl.isNotEmpty) return e.logoUrl;
  }
  return null;
}

class _ZPhoneView extends StatefulWidget {
  const _ZPhoneView({this.openToRepos = false, this.scopeToReading = false});

  /// See [ZangetsuSourcesScreen.openToRepos].
  final bool openToRepos;

  /// See [ZangetsuSourcesScreen.scopeToReading].
  final bool scopeToReading;

  @override
  State<_ZPhoneView> createState() => _ZPhoneViewState();
}

class _ZPhoneViewState extends State<_ZPhoneView> {
  final _searchCtrl = TextEditingController();
  String _query = '';

  /// User-toggled escape hatch out of the reading-only scope. Only consulted
  /// when [ZangetsuSourcesScreen.scopeToReading] is true; irrelevant (and
  /// never surfaced) otherwise.
  bool _showAll = false;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  /// Desktop toolbar keeps navigation and repository creation in normal flow.
  /// The shared provider toolbar (graphite segmented switch, square icon
  /// buttons, secondary Add button), so Zangetsu looks like every other
  /// ecosystem; the screen lays its own search field out below it.
  Widget _desktopToolbar(BuildContext context) => DesktopSourcesToolbar(
    tabs: [context.l10n.installed, context.l10n.repositories],
    actions: [
      // Builder: reaches the F5 keys scope the same way the other screens do.
      Builder(
        builder: (inner) => IconButton(
          tooltip: inner.l10n.refreshRepositoriesF5,
          icon: const Icon(Icons.refresh_rounded),
          onPressed: () => DesktopSourcesKeys.maybeOf(inner)?.refresh(),
        ),
      ),
    ],
    addLabel: context.l10n.addZangetsuRepo,
    addKey: const ValueKey('desktop-add-zangetsu-repo'),
    onAdd: () => _showAddRepoDialog(context),
  );

  /// F5 on Windows (src-13 A): re-fetch every repository.
  void _refreshAllRepos(BuildContext context) {
    final bloc = context.read<SourcesBloc>();
    for (final repo in bloc.state.repos) {
      bloc.add(RepoRefreshed(repo.url));
    }
  }

  @override
  Widget build(BuildContext context) {
    // Windows: the desktop settings look whatever opened the screen
    // (src-3 A), plus Ctrl+F / Esc / F5 (src-13 A).
    if (desktopPanelsEnabled) {
      return DesktopProviderScope(
        child: DesktopSourcesKeys(
          onRefresh: () => _refreshAllRepos(context),
          child: Builder(builder: _build),
        ),
      );
    }
    return _build(context);
  }

  Widget _build(BuildContext context) {
    final readingOnly = widget.scopeToReading && !_showAll;
    final desktop = DesktopSettingsScope.contains(context);
    return BlocListener<SourcesBloc, SourcesState>(
      listenWhen: (a, b) =>
          b.notice != null &&
          (a.notice != b.notice || a.noticeSeq != b.noticeSeq),
      listener: (context, state) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(state.notice!)));
      },
      child: DefaultTabController(
        length: 2,
        initialIndex: widget.openToRepos ? 1 : 0,
        child: Scaffold(
          backgroundColor: AppColors.bg,
          appBar: desktop
              ? settingsAppBar(
                  widget.scopeToReading
                      ? 'Manga & Novel providers'
                      : context.l10n.zangetsuProviders,
                )
              : AppBar(
                  title: Text(
                    widget.scopeToReading
                        ? 'Manga & Novel providers'
                        : context.l10n.zangetsuProviders,
                    style: AppText.barTitle,
                  ),
                  bottom: TabBar(
                    indicatorColor: AppColors.accent,
                    indicatorSize: TabBarIndicatorSize.label,
                    labelColor: AppColors.textPrimary,
                    unselectedLabelColor: AppColors.textSecondary,
                    labelStyle: AppText.headline,
                    unselectedLabelStyle: AppText.headline,
                    dividerHeight: 0,
                    tabs: [
                      Tab(text: context.l10n.installed),
                      Tab(text: context.l10n.repositories),
                    ],
                  ),
                ),
          floatingActionButton: desktop
              ? null
              : FloatingActionButton.extended(
                  backgroundColor: AppColors.accent,
                  foregroundColor: Colors.white,
                  onPressed: () => _showAddRepoDialog(context),
                  icon: const Icon(Icons.add),
                  label: Text(
                    context.l10n.addZangetsuRepo,
                    style: AppText.button.copyWith(color: Colors.white),
                  ),
                ),
          body: Column(
            children: [
              if (desktop) _desktopToolbar(context),
              Padding(
                padding: desktop
                    ? const EdgeInsets.fromLTRB(22, 12, 22, 0)
                    : const EdgeInsets.fromLTRB(16, 12, 16, 0),
                child: SourcesSearchField(
                  controller: _searchCtrl,
                  onChanged: (q) => setState(() => _query = q),
                ),
              ),
              // Scoped-entry affordance (Task E3 fix round 1): only shown
              // when opened from the Manga & Novel row. Guarantees the user
              // can always reach every installed source, scoped or not.
              if (widget.scopeToReading)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _showAll
                              ? context.l10n.showingEveryInstalledProvider
                              : context.l10n.showingMangaNovelProviders,
                          style: AppText.caption,
                        ),
                      ),
                      TextButton(
                        onPressed: () => setState(() => _showAll = !_showAll),
                        child: Text(
                          _showAll
                              ? context.l10n.mangaNovelOnly
                              : context.l10n.showAllProviders,
                        ),
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: TabBarView(
                  children: [
                    ListView(
                      padding: desktop
                          ? const EdgeInsets.fromLTRB(22, 12, 22, 24)
                          : const EdgeInsets.fromLTRB(16, 12, 16, 96),
                      children: [
                        _ZInstalledSection(
                          query: _query,
                          readingOnly: readingOnly,
                        ),
                      ],
                    ),
                    ListView(
                      padding: desktop
                          ? const EdgeInsets.fromLTRB(22, 12, 22, 24)
                          : const EdgeInsets.fromLTRB(16, 12, 16, 96),
                      children: [_ZReposSection(query: _query)],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Future<void> _showAddRepoDialog(BuildContext context) {
  final bloc = context.read<SourcesBloc>();
  // Root dialog routes do not inherit the content navigator's scope marker.
  // Capture it explicitly so the form keeps its Windows presentation.
  final desktop = DesktopSettingsScope.contains(context);
  return showDialog<void>(
    context: context,
    builder: (_) => desktop
        ? DesktopSettingsScope(child: _ZAddRepoDialog(bloc: bloc))
        : _ZAddRepoDialog(bloc: bloc),
  );
}

/// Installed zone body for phone — the JS provider groups by origin repo.
/// Hides when empty with an empty-state line + hint.
class _ZInstalledSection extends StatelessWidget {
  const _ZInstalledSection({this.query = '', this.readingOnly = false});

  final String query;

  /// Task E3 fix round 1: when true, only manga/novel entries are shown
  /// (the Manga & Novel hub row's scoped view). Default false is today's
  /// unfiltered behavior, unchanged.
  final bool readingOnly;

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<SourcesBloc, SourcesState>(
      buildWhen: (a, b) => a.installed != b.installed || a.repos != b.repos,
      builder: (context, state) {
        final entries = state.installed
            .where(
              (e) => sourceSearchMatches(
                query,
                e.displayName.isNotEmpty ? e.displayName : e.name,
              ),
            )
            .where((e) => !readingOnly || _isReadingEntry(e))
            .toList();
        if (entries.isEmpty) {
          return EmptyState(
            icon: Icons.dns_rounded,
            message: query.trim().isEmpty
                ? (readingOnly
                      ? context.l10n.noMangaNovelProvidersInstalled
                      : context.l10n.noProvidersInstalled)
                : context.l10n.noInstalledProvidersMatchQuery(query.trim()),
          );
        }
        // Group by origin repo. Bundled first, then repos alphabetically by
        // their resolved display name.
        final groups = <String, List<ProviderRegistryEntry>>{};
        for (final e in entries) {
          final key = e.originRepoUrl.isEmpty
              ? kBundledRepoUrl
              : e.originRepoUrl;
          groups.putIfAbsent(key, () => []).add(e);
        }
        final repoByUrl = {for (final r in state.repos) r.url: r};
        String nameFor(String repoUrl) {
          if (repoUrl == kBundledRepoUrl) return context.l10n.builtIn;
          final repo = repoByUrl[repoUrl];
          if (repo != null) return repo.displayName;
          // Fall back to a display name snapshotted on an entry, else the URL.
          final snap = groups[repoUrl]!
              .map((e) => e.displayName)
              .firstWhere((n) => n.isNotEmpty, orElse: () => repoUrl);
          return snap;
        }

        final keys = groups.keys.toList()
          ..sort((a, b) {
            if (a == kBundledRepoUrl) return -1;
            if (b == kBundledRepoUrl) return 1;
            return nameFor(a).toLowerCase().compareTo(nameFor(b).toLowerCase());
          });

        return Column(
          children: [
            for (final key in keys)
              _ZInstalledGroup(
                title: nameFor(key),
                repoUrl: key,
                searching: query.trim().isNotEmpty,
                entries: groups[key]!
                  ..sort((a, b) {
                    final an = a.displayName.isNotEmpty
                        ? a.displayName
                        : a.name;
                    final bn = b.displayName.isNotEmpty
                        ? b.displayName
                        : b.name;
                    return an.toLowerCase().compareTo(bn.toLowerCase());
                  }),
              ),
          ],
        );
      },
    );
  }
}

/// sourceTypeOf is the app's one ProviderType resolver — reused here for the
/// Manga & Novel scoped view rather than re-derived.
bool _isReadingEntry(ProviderRegistryEntry e) {
  final t = sourceTypeOf(e.name);
  return t == ProviderType.manga || t == ProviderType.novel;
}

/// Repositories zone body for phone — repo rows with browse/install.
class _ZReposSection extends StatelessWidget {
  const _ZReposSection({this.query = ''});

  final String query;

  @override
  Widget build(BuildContext context) {
    final searching = query.trim().isNotEmpty;
    return BlocBuilder<SourcesBloc, SourcesState>(
      buildWhen: (a, b) => a.repos != b.repos || a.installed != b.installed,
      builder: (context, state) {
        // Search: keep only repos with at least one matching source.
        final all = !searching
            ? state.repos
            : [
                for (final r in state.repos)
                  if (r.sources.any(
                    (s) => sourceSearchMatches(query, s.name, s.lang),
                  ))
                    r,
              ];
        if (all.isEmpty) {
          return EmptyState(
            icon: Icons.cloud_off_rounded,
            message: searching
                ? context.l10n.noProvidersMatchQuery(query.trim())
                : context.l10n.noReposAddedYetTap(context.l10n.addRepo),
          );
        }
        final installedKeys = state.installedKeys;
        final updatableKeys = state.updatableKeys;
        return Column(
          children: [
            for (final repo in all)
              _ZRepoSection(
                repo: repo,
                installedKeys: installedKeys,
                updatableKeys: updatableKeys,
                query: query,
              ),
          ],
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Lifted verbatim from sources_screen.dart — Installed tab widgets.
// (renamed with a Z prefix to avoid collisions with the originals)
// ---------------------------------------------------------------------------

class _ZInstalledGroup extends StatefulWidget {
  const _ZInstalledGroup({
    required this.title,
    required this.repoUrl,
    required this.entries,
    this.searching = false,
  });

  final String title;
  final String repoUrl;
  final List<ProviderRegistryEntry> entries;

  /// True while a search query is active — the group stays expanded so its
  /// matches are visible.
  final bool searching;

  @override
  State<_ZInstalledGroup> createState() => _ZInstalledGroupState();
}

class _ZInstalledGroupState extends State<_ZInstalledGroup> {
  bool _expanded = true;

  @override
  Widget build(BuildContext context) {
    final entries = widget.entries;
    if (DesktopSettingsScope.contains(context)) {
      // Windows: the flat grouped list of the CloudStream / Aniyomi pages.
      final open = _expanded || widget.searching;
      return Padding(
        padding: const EdgeInsets.only(bottom: 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _ZDesktopGroupHeader(
              toggleKey: ValueKey('desktop-source-group-${widget.repoUrl}'),
              title: widget.title,
              count: entries.length,
              expanded: open,
              onToggle: () => setState(() => _expanded = !_expanded),
            ),
            if (open)
              _ZDesktopGroupBody(
                children: [
                  for (final entry in entries) _ZInstalledRow(entry: entry),
                ],
              ),
          ],
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => setState(() => _expanded = !_expanded),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(4, 4, 8, 8),
            child: Row(
              children: [
                AnimatedRotation(
                  turns: _expanded ? 0 : -0.25,
                  duration: const Duration(milliseconds: 200),
                  child: const Icon(
                    Icons.expand_more,
                    color: AppColors.textTertiary,
                    size: 20,
                  ),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    widget.title.toUpperCase(),
                    style: AppText.overline.copyWith(
                      color: AppColors.textTertiary,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Text(
                  '${entries.length}',
                  style: AppText.overline.copyWith(
                    color: AppColors.textTertiary,
                  ),
                ),
              ],
            ),
          ),
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
          alignment: Alignment.topCenter,
          // A live search forces the group open so matches are visible.
          child: !(_expanded || widget.searching)
              ? const SizedBox(width: double.infinity)
              : Container(
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Column(
                    children: [
                      for (var i = 0; i < entries.length; i++) ...[
                        if (i > 0)
                          const Divider(
                            height: 0.5,
                            thickness: 0.5,
                            color: AppColors.hairline,
                          ),
                        _ZInstalledRow(entry: entries[i]),
                      ],
                    ],
                  ),
                ),
        ),
        const SizedBox(height: 18),
      ],
    );
  }
}

class _ZInstalledRow extends StatelessWidget {
  const _ZInstalledRow({required this.entry});
  final ProviderRegistryEntry entry;

  String get _key =>
      ProviderRegistry.providerKey(entry.originRepoUrl, entry.name);

  Future<void> _confirmRemove(BuildContext context) async {
    final bloc = context.read<SourcesBloc>();
    final name = entry.displayName.isNotEmpty ? entry.displayName : entry.name;
    final ok = await AppDialog.confirm(
      context,
      title: context.l10n.removeNameQuestion(name),
      message: context.l10n.theProviderWillBeRemovedFromYourInstalledSources,
      confirmLabel: context.l10n.removeDownloadTooltip,
      destructive: true,
    );
    if (ok != true) return;
    bloc.add(SourceUninstalled(_key, displayName: name));
  }

  /// Opens this source's settings page (desktop button and menu).
  void _openSettings(BuildContext context, String name) =>
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => SourceSettingsScreen(
            sourceId: entry.name,
            repoUrl: entry.originRepoUrl,
            displayName: name,
          ),
        ),
      );

  /// Windows row, laid out like a CloudStream / Aniyomi installed row: the
  /// source icon, name and 'repo • v1.2' line, then small icon actions on
  /// the right (update when one waits, source settings, the enable switch
  /// and remove). Long names wrap rather than push the actions away.
  Widget _desktopRow(
    BuildContext context,
    String name,
    String meta,
    String? logo,
    bool hasUpdate,
    String? newVersion,
  ) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 6, 8),
    child: Row(
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.only(end: 12),
          child: SourceIconTile(name: name, icon: logo),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                name,
                style: AppText.headline.copyWith(
                  fontSize: 15,
                  color: entry.enabled ? null : AppColors.textSecondary,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                meta,
                style: AppText.caption.copyWith(
                  color: hasUpdate ? AppColors.accent : null,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        if (hasUpdate)
          _zDesktopIconAction(
            key: ValueKey('desktop-source-update-$_key'),
            icon: Icons.download_rounded,
            tooltip: 'Update to v$newVersion',
            color: AppColors.accent,
            onPressed: () =>
                context.read<SourcesBloc>().add(SourceUpdated(_key)),
          ),
        _zDesktopIconAction(
          key: ValueKey('desktop-source-settings-$_key'),
          icon: Icons.tune_rounded,
          tooltip: context.l10n.sourceSettings,
          onPressed: () => _openSettings(context, name),
        ),
        Semantics(
          label: '$name enabled',
          child: Tooltip(
            message: entry.enabled ? context.l10n.disable : context.l10n.enable,
            child: Switch(
              key: ValueKey('desktop-source-enabled-$_key'),
              value: entry.enabled,
              activeThumbColor: AppColors.accent,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onChanged: (value) => context.read<SourcesBloc>().add(
                SourceEnabledToggled(_key, enabled: value),
              ),
            ),
          ),
        ),
        if (!entry.isBundled)
          _zDesktopIconAction(
            key: ValueKey('desktop-source-remove-$_key'),
            icon: Icons.delete_outline_rounded,
            tooltip: context.l10n.navTabsRemove,
            onPressed: () => _confirmRemove(context),
          ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final bundled = entry.isBundled;
    final name = entry.displayName.isNotEmpty ? entry.displayName : entry.name;
    final state = context.read<SourcesBloc>().state;
    final hasUpdate = state.hasUpdate(_key);
    final newVersion = state.manifestVersions[_key];
    final meta = hasUpdate
        ? 'repo • v${entry.version} → v$newVersion'
        : '${bundled ? 'built-in' : 'repo'} • v${entry.version}';
    // Manifest first, install-time snapshot as the offline fallback.
    final saved = entry.logoUrl;
    final logo = state.manifestLogos[_key] ?? (saved.isEmpty ? null : saved);
    if (DesktopSettingsScope.contains(context)) {
      // Windows: any repository that lists this source may carry its logo.
      final desktopLogo = logo ?? _zLogoById(state, entry.name);
      // Hover highlight + right-click with the row's actions (src-13 B).
      return DesktopSourceRow(
        tooltip: '$name · $meta',
        items: () => desktopSourceMenuItems(
          context,
          onUpdate: hasUpdate
              ? () => context.read<SourcesBloc>().add(SourceUpdated(_key))
              : null,
          updateLabel: hasUpdate ? 'Update to v$newVersion' : null,
          onSettings: () => _openSettings(context, name),
          onUninstall: bundled ? null : () => _confirmRemove(context),
          uninstallLabel: context.l10n.navTabsRemove,
          extra: [
            DesktopMenuItem<Object?>(
              label: entry.enabled ? context.l10n.disable : context.l10n.enable,
              icon: entry.enabled
                  ? Icons.toggle_off_outlined
                  : Icons.toggle_on_outlined,
              onTap: () => context.read<SourcesBloc>().add(
                SourceEnabledToggled(_key, enabled: !entry.enabled),
              ),
            ),
          ],
        ),
        child: _desktopRow(
          context,
          name,
          meta,
          desktopLogo,
          hasUpdate,
          newVersion,
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 6, 8),
      child: Row(
        children: [
          // The repo manifest's `logo`, with the install-time snapshot as the
          // offline fallback. Letter tile when neither has one.
          Padding(
            padding: const EdgeInsetsDirectional.only(end: 12),
            child: SourceIconTile(name: name, icon: logo),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  style: AppText.headline.copyWith(fontSize: 15),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                Text(
                  meta,
                  style: AppText.caption.copyWith(
                    color: hasUpdate ? AppColors.accent : null,
                  ),
                ),
              ],
            ),
          ),
          if (hasUpdate)
            IconButton(
              tooltip: 'Update to v$newVersion',
              icon: const Icon(Icons.download_rounded, size: 20),
              color: AppColors.accent,
              onPressed: () =>
                  context.read<SourcesBloc>().add(SourceUpdated(_key)),
            ),
          Switch.adaptive(
            value: entry.enabled,
            activeThumbColor: AppColors.accent,
            onChanged: (v) => context.read<SourcesBloc>().add(
              SourceEnabledToggled(_key, enabled: v),
            ),
          ),
          IconButton(
            tooltip: context.l10n.sourceSettings,
            icon: const Icon(Icons.tune_rounded, size: 20),
            color: AppColors.textSecondary,
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => SourceSettingsScreen(
                  sourceId: entry.name,
                  repoUrl: entry.originRepoUrl,
                  displayName: name,
                ),
              ),
            ),
          ),
          if (!bundled)
            IconButton(
              tooltip: context.l10n.navTabsRemove,
              icon: const Icon(Icons.delete_outline_rounded, size: 20),
              color: AppColors.textSecondary,
              onPressed: () => _confirmRemove(context),
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Lifted verbatim from sources_screen.dart — Repos tab widgets.
// ---------------------------------------------------------------------------

class _ZRepoSection extends StatefulWidget {
  const _ZRepoSection({
    required this.repo,
    required this.installedKeys,
    required this.updatableKeys,
    this.query = '',
  });

  final ProviderRepo repo;
  final Set<String> installedKeys;
  final Set<String> updatableKeys;

  /// Live search query — filters the source rows; a non-empty query also
  /// forces the section open so matches are visible.
  final String query;

  @override
  State<_ZRepoSection> createState() => _ZRepoSectionState();
}

class _ZRepoSectionState extends State<_ZRepoSection> {
  bool _expanded = true;

  ProviderRepo get repo => widget.repo;
  Set<String> get installedKeys => widget.installedKeys;
  Set<String> get updatableKeys => widget.updatableKeys;

  int get _updateCount => repo.sources
      .where(
        (s) => updatableKeys.contains(
          ProviderRegistry.providerKey(repo.url, s.id),
        ),
      )
      .length;

  Future<void> _remove(BuildContext context) async {
    final bloc = context.read<SourcesBloc>();
    final ok = await AppDialog.confirm(
      context,
      title: context.l10n.removeRepo,
      message:
          context.l10n.alreadyInstalledSourcesFromRepoStay(repo.displayName) +
          context.l10n.youCanAddRepoBackLater,
      confirmLabel: context.l10n.removeDownloadTooltip,
      destructive: true,
    );
    if (ok != true) return;
    bloc.add(RepoRemoved(repo.url, displayName: repo.displayName));
  }

  /// Windows repository group, laid out like the CloudStream / Aniyomi
  /// pages: a small 'REPO NAME 12' header with icon actions on its right
  /// (check for updates, update all when updates wait, remove repo), then
  /// the repository's sources on one rounded surface, each with a small
  /// Install action or the 'Installed' status and its '...' menu.
  Widget _desktopRepository(BuildContext context) {
    final open = _expanded || widget.query.trim().isNotEmpty;
    final sources = [
      for (final source in repo.sources)
        if ((!source.nsfw || sl<PlaybackPrefs>().nsfwSources) &&
            sourceSearchMatches(widget.query, source.name, source.lang))
          source,
    ];
    // A search that matches nothing in this repository hides the whole
    // group, like the CloudStream / Aniyomi pages, instead of leaving a
    // bare header with no rows under it.
    if (widget.query.trim().isNotEmpty &&
        sources.isEmpty &&
        repo.sources.isNotEmpty) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _ZDesktopGroupHeader(
            toggleKey: ValueKey('desktop-repository-${repo.url}'),
            title: repo.displayName,
            // The rows actually shown (NSFW hidden, search applied).
            count: sources.length,
            expanded: open,
            subtitle: _updateCount > 0
                ? context.l10n.nUpdatesAvailable(_updateCount)
                : null,
            subtitleAccent: _updateCount > 0,
            onToggle: () => setState(() => _expanded = !_expanded),
            actions: [
              _zDesktopIconAction(
                key: ValueKey('desktop-repository-refresh-${repo.url}'),
                icon: Icons.refresh_rounded,
                tooltip: context.l10n.checkForUpdates,
                onPressed: () =>
                    context.read<SourcesBloc>().add(RepoRefreshed(repo.url)),
              ),
              if (_updateCount > 0)
                _zDesktopIconAction(
                  key: ValueKey('desktop-repository-update-all-${repo.url}'),
                  icon: Icons.download_rounded,
                  tooltip: context.l10n.updateAllCount(_updateCount),
                  color: AppColors.accent,
                  onPressed: () =>
                      context.read<SourcesBloc>().add(RepoUpdated(repo.url)),
                ),
              _zDesktopIconAction(
                key: ValueKey('desktop-repository-remove-${repo.url}'),
                icon: Icons.delete_outline_rounded,
                tooltip: context.l10n.removeRepo2,
                onPressed: () => _remove(context),
              ),
            ],
          ),
          if (open)
            if (repo.sources.isEmpty)
              _ZDesktopGroupBody(
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: Text(
                      context.l10n.noSourcesInThisRepoYet,
                      textAlign: TextAlign.center,
                      style: AppText.caption,
                    ),
                  ),
                ],
              )
            else if (sources.isEmpty)
              // Every source here is 18+ and NSFW sources are switched off.
              _ZDesktopGroupBody(
                children: [
                  Padding(
                    key: ValueKey('desktop-repository-hidden-${repo.url}'),
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: Text(
                      context.l10n.sourcesMarked18Hidden,
                      textAlign: TextAlign.center,
                      style: AppText.caption,
                    ),
                  ),
                ],
              )
            else
              _ZDesktopGroupBody(
                children: [
                  for (final source in sources)
                    _ZRepoSourceRow(
                      repo: repo,
                      source: source,
                      installed: installedKeys.contains(
                        ProviderRegistry.providerKey(repo.url, source.id),
                      ),
                      hasUpdate: updatableKeys.contains(
                        ProviderRegistry.providerKey(repo.url, source.id),
                      ),
                    ),
                ],
              ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (DesktopSettingsScope.contains(context)) {
      return _desktopRepository(context);
    }
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 4, 12),
            child: Row(
              children: [
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => setState(() => _expanded = !_expanded),
                    child: Row(
                      children: [
                        AnimatedRotation(
                          turns: _expanded ? 0 : -0.25,
                          duration: const Duration(milliseconds: 200),
                          child: const Icon(
                            Icons.expand_more,
                            color: AppColors.textSecondary,
                            size: 22,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                repo.displayName,
                                style: AppText.headline,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              const SizedBox(height: 2),
                              Text(
                                _updateCount > 0
                                    ? '${repo.sources.length} sources • $_updateCount update${_updateCount == 1 ? '' : 's'}'
                                    : '${repo.sources.length} sources',
                                style: AppText.caption.copyWith(
                                  color: _updateCount > 0
                                      ? AppColors.accent
                                      : AppColors.textTertiary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (_updateCount > 0)
                  TextButton.icon(
                    onPressed: () =>
                        context.read<SourcesBloc>().add(RepoUpdated(repo.url)),
                    icon: const Icon(Icons.download_rounded, size: 18),
                    label: Text(context.l10n.updateAllCount(_updateCount)),
                    style: TextButton.styleFrom(
                      foregroundColor: AppColors.accent,
                    ),
                  ),
                PopupMenuButton<String>(
                  icon: const Icon(
                    Icons.more_vert,
                    color: AppColors.textSecondary,
                  ),
                  color: AppColors.surface2,
                  onSelected: (v) {
                    if (v == 'remove') _remove(context);
                    if (v == 'update') {
                      context.read<SourcesBloc>().add(RepoUpdated(repo.url));
                    }
                    if (v == 'refresh') {
                      context.read<SourcesBloc>().add(RepoRefreshed(repo.url));
                    }
                  },
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: 'refresh',
                      child: Text(
                        context.l10n.checkForUpdates,
                        style: AppText.body.copyWith(
                          color: AppColors.textPrimary,
                        ),
                      ),
                    ),
                    if (_updateCount > 0)
                      PopupMenuItem(
                        value: 'update',
                        child: Text(
                          'Update all ($_updateCount)',
                          style: AppText.body.copyWith(color: AppColors.accent),
                        ),
                      ),
                    PopupMenuItem(
                      value: 'remove',
                      child: Text(
                        context.l10n.removeRepo2,
                        style: AppText.body.copyWith(
                          color: AppColors.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          // Collapsible source list.
          AnimatedSize(
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOut,
            alignment: Alignment.topCenter,
            // A live search forces the section open so matches are visible.
            child: !(_expanded || widget.query.trim().isNotEmpty)
                ? const SizedBox(width: double.infinity)
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (repo.sources.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          child: Text(
                            context.l10n.noSourcesInThisRepoYet,
                            textAlign: TextAlign.center,
                            style: AppText.caption,
                          ),
                        )
                      else
                        // Hide NSFW sources unless the Privacy toggle is on;
                        // a live search also filters by name/lang.
                        for (final source in repo.sources.where(
                          (s) =>
                              (!s.nsfw || sl<PlaybackPrefs>().nsfwSources) &&
                              sourceSearchMatches(widget.query, s.name, s.lang),
                        )) ...[
                          const Divider(
                            height: 0.5,
                            thickness: 0.5,
                            color: AppColors.hairline,
                          ),
                          _ZRepoSourceRow(
                            repo: repo,
                            source: source,
                            installed: installedKeys.contains(
                              ProviderRegistry.providerKey(repo.url, source.id),
                            ),
                            hasUpdate: updatableKeys.contains(
                              ProviderRegistry.providerKey(repo.url, source.id),
                            ),
                          ),
                        ],
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

/// Small context.l10n.nsfw chip shown next to a source flagged 18+ in its manifest.
class _ZNsfwBadge extends StatelessWidget {
  const _ZNsfwBadge();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: AppColors.accent.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: AppColors.accent.withValues(alpha: 0.5)),
      ),
      child: Text(
        context.l10n.nsfw,
        style: AppText.overline.copyWith(
          color: AppColors.accent,
          fontWeight: FontWeight.w700,
          fontSize: 9,
          letterSpacing: 0.5,
        ),
      ),
    );
  }
}

class _ZRepoSourceRow extends StatelessWidget {
  const _ZRepoSourceRow({
    required this.repo,
    required this.source,
    required this.installed,
    required this.hasUpdate,
  });

  final ProviderRepo repo;
  final RepoSource source;
  final bool installed;
  final bool hasUpdate;

  String get _key => ProviderRegistry.providerKey(repo.url, source.id);

  void _install(BuildContext context) {
    context.read<SourcesBloc>().add(
      SourceInstalled(repo: repo, source: source),
    );
  }

  void _update(BuildContext context) {
    context.read<SourcesBloc>().add(SourceUpdated(_key));
  }

  Future<void> _uninstall(BuildContext context) async {
    final bloc = context.read<SourcesBloc>();
    final ok = await AppDialog.confirm(
      context,
      title: context.l10n.uninstallNameQuestion(source.name),
      message: context.l10n.theProviderWillBeRemovedFromYourInstalledSources,
      confirmLabel: context.l10n.uninstall,
      destructive: true,
    );
    if (ok != true) return;
    bloc.add(SourceUninstalled(_key, displayName: source.name));
  }

  /// Windows actions for this catalogue row: one list for the '...' menu
  /// and right-click (src-6 B / src-13 B).
  List<DesktopMenuItem<Object?>> _menuItems(BuildContext context) =>
      desktopSourceMenuItems(
        context,
        onInstall: installed ? null : () => _install(context),
        onUpdate: installed && hasUpdate ? () => _update(context) : null,
        onSettings: installed
            ? () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => SourceSettingsScreen(
                    sourceId: source.id,
                    repoUrl: repo.url,
                    displayName: source.name,
                  ),
                ),
              )
            : null,
        onUninstall: installed ? () => _uninstall(context) : null,
      );

  /// Windows catalogue row, laid out like a CloudStream repository row: the
  /// source icon, name and 'en • v1.0' line, then a small accent Install
  /// icon, or the 'Installed' status with its '...' menu (Update / Source
  /// settings / Uninstall, the same list as right-click; src-6 B). The
  /// handlers and confirm dialogs are the phone row's.
  Widget _desktopSource(BuildContext context) {
    final state = context.read<SourcesBloc>().state;
    final logo =
        ProviderReposRegistry.resolveLogoUrl(repo, source) ??
        _zLogoById(state, source.id);
    return DesktopSourceRow(
      tooltip: '${source.name} · ${source.lang} · v${source.version}',
      items: () => _menuItems(context),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(
          children: [
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 12),
              child: SourceIconTile(name: source.name, icon: logo),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        source.name,
                        style: AppText.headline.copyWith(fontSize: 15),
                      ),
                      if (source.nsfw) const _ZNsfwBadge(),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${source.lang} • v${source.version}',
                    style: AppText.caption,
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (!installed)
              _zDesktopIconAction(
                key: ValueKey('desktop-repo-install-$_key'),
                icon: Icons.download_rounded,
                tooltip: context.l10n.install,
                color: AppColors.accent,
                onPressed: () => _install(context),
              )
            else
              DesktopInstalledActions(
                items: () => _menuItems(context),
                updateAvailable: hasUpdate,
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (DesktopSettingsScope.contains(context)) {
      return _desktopSource(context);
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
      child: Row(
        children: [
          // The manifest may declare a `logo`, relative to itself.
          Padding(
            padding: const EdgeInsetsDirectional.only(end: 12),
            child: SourceIconTile(
              name: source.name,
              icon: ProviderReposRegistry.resolveLogoUrl(repo, source),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        source.name,
                        style: AppText.headline.copyWith(fontSize: 15),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (source.nsfw) ...[
                      const SizedBox(width: 8),
                      const _ZNsfwBadge(),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  '${source.lang} • v${source.version}',
                  style: AppText.caption,
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (installed && hasUpdate)
            FilledButton.icon(
              onPressed: () => _update(context),
              icon: const Icon(Icons.download_rounded, size: 18),
              label: Text(context.l10n.update),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.accent,
                foregroundColor: Colors.white,
                elevation: 0,
                minimumSize: const Size(96, 36),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
            )
          else if (installed)
            OutlinedButton(
              onPressed: () => _uninstall(context),
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.textSecondary,
                side: BorderSide(
                  color: AppColors.textSecondary.withValues(alpha: 0.4),
                ),
                minimumSize: const Size(96, 36),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              child: Text(context.l10n.installed),
            )
          else
            FilledButton(
              onPressed: () => _install(context),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.accent,
                foregroundColor: Colors.white,
                elevation: 0,
                minimumSize: const Size(96, 36),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              child: Text(context.l10n.install),
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Lifted verbatim from sources_screen.dart — Add-repo dialog.
// ---------------------------------------------------------------------------

class _ZAddRepoDialog extends StatefulWidget {
  const _ZAddRepoDialog({required this.bloc});

  final SourcesBloc bloc;

  @override
  State<_ZAddRepoDialog> createState() => _ZAddRepoDialogState();
}

class _ZAddRepoDialogState extends State<_ZAddRepoDialog> {
  final _urlCtrl = TextEditingController();
  final _nameCtrl = TextEditingController();
  bool _loading = false;
  String? _error;

  @override
  void dispose() {
    _urlCtrl.dispose();
    _nameCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final url = _urlCtrl.text.trim();
    if (url.isEmpty) {
      setState(() => _error = context.l10n.enterManifestUrl);
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    final name = _nameCtrl.text.trim();
    // The bloc emits the "Added …" notice on success; on failure it returns
    // the message so we can render it inline and keep the dialog open.
    final error = await widget.bloc.addRepo(
      url,
      customName: name.isEmpty ? null : name,
    );
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _loading = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final desktop = DesktopSettingsScope.contains(context);
    return AlertDialog(
      constraints: desktop
          ? BoxConstraints(
              maxWidth: 560,
              maxHeight: MediaQuery.sizeOf(context).height * .85,
            )
          : null,
      shape: desktop
          ? RoundedRectangleBorder(borderRadius: BorderRadius.circular(20))
          : null,
      insetPadding: desktop
          ? const EdgeInsets.all(24)
          : const EdgeInsets.symmetric(horizontal: 40, vertical: 24),
      backgroundColor: AppColors.surface,
      title: Text(context.l10n.addRepo, style: AppText.headline),
      content: SizedBox(
        width: desktop ? 480 : null,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _nameCtrl,
                enabled: !_loading,
                cursorColor: AppColors.accent,
                style: AppText.body.copyWith(color: AppColors.textPrimary),
                textCapitalization: TextCapitalization.words,
                decoration: InputDecoration(
                  labelText: context.l10n.customNameOptional,
                  hintText: context.l10n.leaveBlankToUseTheRepoSOwnName,
                ),
              ),
              const SizedBox(height: 12),
              // Windows: clipboard pre-fill + drop a link / file (src-12 B).
              DesktopAddRepoAssist(
                controller: _urlCtrl,
                onFilled: () {
                  if (_error != null) setState(() => _error = null);
                },
                child: TextField(
                  controller: _urlCtrl,
                  enabled: !_loading,
                  autofocus: true,
                  keyboardType: TextInputType.url,
                  cursorColor: AppColors.accent,
                  style: AppText.body.copyWith(color: AppColors.textPrimary),
                  // Windows: Enter adds the (pre-filled) link (src-12 B).
                  onSubmitted: desktopPanelsEnabled
                      ? (_) => _loading ? null : _submit()
                      : null,
                  decoration: InputDecoration(
                    labelText: context.l10n.manifestUrl,
                    hintText: context.l10n.manifestUrlHint,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Text(context.l10n.pasteRepoIndexJsonUrl, style: AppText.caption),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  style: AppText.caption.copyWith(color: AppColors.accent),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _loading ? null : () => Navigator.of(context).pop(),
          child: Text(
            context.l10n.cancel,
            style: AppText.body.copyWith(color: AppColors.textSecondary),
          ),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: AppColors.accent,
            foregroundColor: Colors.white,
          ),
          onPressed: _loading ? null : _submit,
          child: _loading
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                )
              : Text(context.l10n.navTabsAdd),
        ),
      ],
    );
  }
}
