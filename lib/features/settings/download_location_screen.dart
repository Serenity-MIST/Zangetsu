import 'package:flutter/material.dart';

import '../../core/desktop/desktop_reveal.dart';
import '../../core/ui/desktop_settings_surface.dart';
import '../../core/di/injector.dart';
import '../../core/download/download_prefs.dart';
import '../../core/theme/app_text.dart';
import '../../l10n/l10n.dart';
import '../../core/ui/settings_widgets.dart';
import 'desktop_settings_workspace.dart' show DesktopSettingsColumn;

/// A clear, human folder name derived from a SAF directory tree URI — the
/// SAME uri downloads are written into — so the label can never misname the
/// real target. E.g.
///   …/tree/primary%3AMovies          → "Internal storage › Movies"
///   …/tree/primary%3AMovies%2FAnime  → "Internal storage › Movies › Anime"
///   …/tree/1A2B-3C4D%3ADownloads     → "SD card › Downloads"
String folderLabelFromUri(Uri treeUri) {
  final segs = treeUri.pathSegments;
  final docId = segs.isEmpty ? '' : Uri.decodeComponent(segs.last);
  final colon = docId.indexOf(':');
  final volume = colon < 0 ? '' : docId.substring(0, colon);
  final path = colon < 0 ? docId : docId.substring(colon + 1);
  final root = volume.isEmpty
      ? null
      : (volume == 'primary' ? 'Internal storage' : 'SD card');
  final parts = path.split('/').where((p) => p.isNotEmpty).toList();
  if (root == null && parts.isEmpty) return 'Folder';
  return [?root, ...parts].join(' › ');
}

/// Lets the user pick a custom download folder on this PC, open it in File
/// Explorer, or reset back to the default Downloads\Zangetsu folder.
class DownloadLocationScreen extends StatefulWidget {
  const DownloadLocationScreen({super.key});

  @override
  State<DownloadLocationScreen> createState() => _DownloadLocationScreenState();
}

class _DownloadLocationScreenState extends State<DownloadLocationScreen> {
  @override
  Widget build(BuildContext context) {
    // Windows reaches this page from the Downloads dock tab, Home and the
    // reader export too, all outside the settings workspace. Provide the
    // desktop settings scope here so it always renders the graphite design,
    // with the column centred in the window since no sidebar stands beside it.
    if (!DesktopSettingsScope.contains(context)) {
      return DesktopSettingsScope(
        standalone: true,
        child: Builder(builder: _page),
      );
    }
    return _page(context);
  }

  /// Windows: pick a folder; a folder that can't be written is refused with
  /// the reason, so the label never names a folder downloads would fail in.
  Future<void> _chooseWindowsFolder() async {
    final prefs = sl<DownloadPrefs>();
    final messenger = ScaffoldMessenger.of(context);
    final changed = await prefs.chooseDesktopFolder();
    if (!mounted) return;
    setState(() {});
    final error = prefs.lastFolderError;
    if (error != null) {
      (messenger..hideCurrentSnackBar()).showSnackBar(
        SnackBar(content: Text(error)),
      );
    } else if (changed) {
      (messenger..hideCurrentSnackBar()).showSnackBar(
        SnackBar(
          content: Text('New downloads will save to ${prefs.locationUri}'),
        ),
      );
    }
  }

  /// Windows: back to Downloads\Zangetsu, applied immediately.
  Future<void> _resetWindowsFolder() async {
    final prefs = sl<DownloadPrefs>();
    final messenger = ScaffoldMessenger.of(context);
    await prefs.resetToDefault();
    if (!mounted) return;
    setState(() {});
    (messenger..hideCurrentSnackBar()).showSnackBar(
      SnackBar(
        content: Text('New downloads will save to ${prefs.locationUri}'),
      ),
    );
  }

  /// Windows: opens the current download folder in File Explorer. The folder
  /// is created on the first download, so a missing one is explained.
  Future<void> _openWindowsFolder(String path) async {
    final messenger = ScaffoldMessenger.of(context);
    if (!await revealInExplorer(path)) {
      (messenger..hideCurrentSnackBar()).showSnackBar(
        const SnackBar(
          content: Text(
            "This folder doesn't exist yet. Zangetsu creates it with your "
            'first download.',
          ),
        ),
      );
    }
  }

  /// Windows page body: the folder as a full path and open/choose/reset
  /// actions, laid out like the Reader page: a plain list from the left edge
  /// whose cards cap themselves at the shared settings width.
  Widget _windowsPage(BuildContext context) {
    final prefs = sl<DownloadPrefs>();
    final current = prefs.locationUri;
    final hasFolder =
        current != null && current.isNotEmpty && !isUriPath(current);
    final fallback = DownloadPrefs.windowsDefaultFolder;
    return Scaffold(
      backgroundColor: settingsPageBackground(context),
      appBar: settingsAppBar(context.l10n.downloadLocation),
      body: ListView(
        padding: DesktopSettingsScope.listPadding(context, top: 4, bottom: 28),
        children: [
          SettingsSectionLabel(context.l10n.currentLocation, first: true),
          SettingsCard(
            children: [
              SettingsTile(
                key: const ValueKey('download-location-current'),
                icon: Icons.folder_rounded,
                title: hasFolder
                    ? current
                    : 'Choose a folder before your first download',
                subtitle: hasFolder && prefs.isDefaultLocation
                    ? 'Default folder'
                    : null,
              ),
              if (hasFolder)
                SettingsTile(
                  key: const ValueKey('download-location-open'),
                  icon: Icons.open_in_new_rounded,
                  title: context.l10n.openInFileExplorer,
                  onTap: () => _openWindowsFolder(current),
                ),
            ],
          ),
          const SettingsSectionLabel('Change location'),
          SettingsCard(
            children: [
              SettingsTile(
                key: const ValueKey('download-location-choose'),
                icon: Icons.folder_open_outlined,
                title: context.l10n.chooseFolder,
                subtitle: 'Pick any folder or drive on this PC',
                onTap: _chooseWindowsFolder,
              ),
              // Hidden while the default is already in use: resetting
              // would change nothing.
              if (!prefs.isDefaultLocation && fallback != null)
                SettingsTile(
                  key: const ValueKey('download-location-reset'),
                  icon: Icons.restore_rounded,
                  title: context.l10n.resetToDefault,
                  subtitle: fallback,
                  onTap: _resetWindowsFolder,
                ),
            ],
          ),
          // Under the cards, starting where the section titles do.
          DesktopSettingsColumn(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(2, 12, 2, 0),
              child: Text(
                context.l10n.newDownloadsSaveHere,
                style: AppText.caption,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Page body. This Windows-only build always shows the desktop folder page.
  Widget _page(BuildContext context) => _windowsPage(context);
}
