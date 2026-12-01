import 'package:flutter/material.dart';

import '../sources/desktop_sources_manager.dart';

/// Entry point for browsing installed sources, reached from the sidebar's
/// Sources page and Home's header action while Z Mode is on (see
/// `HomeBrowseSourcesAction`).
///
/// On Windows this is the two-pane [DesktopSourcesManager] (tabs -> chips,
/// Providers hub and per-ecosystem screens folded in). It sits in the shell's
/// IndexedStack, so no Back button and no autofocus. The former TV hand-off
/// and phone tab layout could never run on Windows and were removed.
class BrowseSourcesScreen extends StatelessWidget {
  const BrowseSourcesScreen({super.key});

  @override
  Widget build(BuildContext context) => const DesktopSourcesManager();
}
