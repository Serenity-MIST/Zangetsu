// Tracker connections: AniList, MyAnimeList, Simkl, MangaBaka.
part of 'settings_screen.dart';

// ---------------------------------------------------------------------------
// Connections (trackers)
// ---------------------------------------------------------------------------

/// Lists the trackers (AniList / MyAnimeList / Simkl / MangaBaka); each opens
/// its own
/// connect/disconnect screen.
class ConnectionsScreen extends StatefulWidget {
  const ConnectionsScreen({super.key});

  @override
  State<ConnectionsScreen> createState() => _ConnectionsScreenState();
}

class _ConnectionsScreenState extends State<ConnectionsScreen> {
  @override
  Widget build(BuildContext context) {
    final trackers = <Tracker>[
      sl<AniListService>(),
      sl<MalService>(),
      sl<SimklService>(),
      sl<MangaBakaService>(),
    ];
    // Windows settings workspace: laid out like the Reader page, a plain list
    // from the left edge whose card caps itself at the shared settings width
    // (centred only when the page fills the window on its own).
    final desktop = DesktopSettingsScope.contains(context);
    final blurb = Text(context.l10n.connectionsBlurb, style: AppText.caption);
    return Scaffold(
      backgroundColor: settingsPageBackground(context),
      appBar: settingsAppBar(context.l10n.connections),
      body: ListView(
        padding: desktop
            ? DesktopSettingsScope.listPadding(context, top: 16, bottom: 28)
            : const EdgeInsets.only(top: 8, bottom: 24),
        children: [
          SettingsCard(
            children: [
              for (final t in trackers)
                SettingsTile(
                  icon: Icons.sync_alt_rounded,
                  title: t.displayName,
                  subtitle: t.isConnected
                      ? (t.viewerName ?? context.l10n.connected)
                      : context.l10n.syncProgressAsYouWatch,
                  onTap: () async {
                    await Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => TrackerSettingsScreen(tracker: t),
                      ),
                    );
                    if (mounted) setState(() {});
                  },
                ),
            ],
          ),
          if (desktop)
            // Under the card, starting where the section titles do.
            DesktopSettingsColumn(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(2, 12, 2, 0),
                child: blurb,
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
              child: blurb,
            ),
        ],
      ),
    );
  }
}
