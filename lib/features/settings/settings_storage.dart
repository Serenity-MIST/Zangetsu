// Storage settings: cache and space used by the app.
part of 'settings_screen.dart';

// ---------------------------------------------------------------------------
// Storage
// ---------------------------------------------------------------------------

class StorageSettingsScreen extends StatefulWidget {
  const StorageSettingsScreen({super.key});

  @override
  State<StorageSettingsScreen> createState() => _StorageSettingsScreenState();
}

class _StorageSettingsScreenState extends State<StorageSettingsScreen> {
  // Windows sizes and clears every bucket in [DesktopStorageDashboard]
  // (set-6), so there is no per-row measuring here.

  /// Opens the app's data folder in File Explorer.
  Future<void> _openAppData() async {
    final messenger = ScaffoldMessenger.of(context);
    if (!await MediaCache.openAppDataFolder()) {
      messenger.showSnackBar(
        const SnackBar(content: Text("The app data folder couldn't be found.")),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final appData = MediaCache.appDataFolder;
    // set-6: one dashboard with a size and Clear per bucket, risky ones
    // confirmed.
    return Scaffold(
      backgroundColor: settingsPageBackground(context),
      appBar: settingsAppBar(context.l10n.storage),
      body: ListView(
        padding: const EdgeInsets.only(top: 8, bottom: 28),
        children: [
          DesktopStorageDashboard(
            onOpenDownloads: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => const DownloadLocationScreen(),
              ),
            ),
          ),
          if (appData != null) ...[
            const SizedBox(height: 12),
            SettingsCard(
              children: [
                // Where settings, sources and caches live on this PC.
                SettingsTile(
                  key: const ValueKey('storage-open-app-data'),
                  icon: Icons.folder_open_outlined,
                  title: context.l10n.openAppDataFolder,
                  subtitle: appData,
                  onTap: _openAppData,
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
