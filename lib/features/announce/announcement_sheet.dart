import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/announce/announcement.dart';
import '../../core/announce/announcement_service.dart';
import '../../core/di/injector.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_text.dart';
import '../../core/ui/desktop_settings_surface.dart' show GraphiteSettingsColors;
import '../../l10n/l10n.dart';

/// Fetch the announcements feed and, if something new arrived, pop the newest
/// one as a bottom sheet over the running UI. [context] must be a live widget
/// context under the app Navigator (call it from a home screen's post-frame).
/// Marks every freshly-arrived announcement as seen afterwards (they remain in
/// the Notifications history), so nothing re-pops on the next launch.
/// Fire-and-forget; never throws in normal use.
Future<void> maybeShowAnnouncement(BuildContext context) async {
  final fresh = await sl<AnnouncementService>().check();
  if (fresh.isEmpty) return;
  if (context.mounted) {
    await showAnnouncementSheet(context, fresh.first);
  }
  final store = sl<AnnouncementStore>();
  for (final a in fresh) {
    await store.markSeen(a.id);
  }
}

/// Show a single announcement as a centred graphite dialog (Esc / click
/// outside / X close it).
Future<void> showAnnouncementSheet(BuildContext context, Announcement a) {
  return showDialog<void>(
    context: context,
    useRootNavigator: true,
    barrierColor: Colors.black.withValues(alpha: 0.6),
    builder: (_) => _AnnouncementSheet(a: a),
  );
}

/// Graphite dialog surface and edge on Windows (matches the desktop settings
/// dialogs and the media info dialog).
// A getter (set-9) so it follows Pure black and custom backgrounds.
Color get _kDesktopSurface => GraphiteSettingsColors.dialog;
Color get _kDesktopEdge => GraphiteSettingsColors.dialogEdge;

/// The announcement dialog: badge, title, date, close button, scrolling
/// image + body and the action buttons.
class _AnnouncementSheet extends StatelessWidget {
  const _AnnouncementSheet({required this.a});

  final Announcement a;

  (IconData, Color) get _badge => switch (a.type) {
    'warning' => (Icons.warning_amber_rounded, const Color(0xFFF2B01E)),
    'update' => (Icons.system_update_rounded, AppColors.accent),
    _ => (Icons.campaign_rounded, AppColors.accent),
  };

  Future<void> _openAction() async {
    final url = a.actionUrl;
    if (url == null) return;
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  @override
  Widget build(BuildContext context) {
    final (icon, tint) = _badge;
    return _desktopDialog(context, icon, tint);
  }

  /// Windows: bounded centred card. Header (badge, title, date, close) stays
  /// fixed, image + body scroll, and the same action buttons sit at the end.
  Widget _desktopDialog(BuildContext context, IconData icon, Color tint) {
    final h = MediaQuery.sizeOf(context).height;
    final hasImage = a.imageUrl != null && a.imageUrl!.isNotEmpty;
    return Dialog(
      backgroundColor: _kDesktopSurface,
      surfaceTintColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(32),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: _kDesktopEdge),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 560, maxHeight: h * 0.85),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 18, 14, 14),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(9),
                    decoration: BoxDecoration(
                      color: tint.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(icon, color: tint, size: 22),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          a.title,
                          style: AppText.headline.copyWith(
                            fontSize: 20,
                            color: AppColors.textPrimary,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (a.date != null && a.date!.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(a.date!, style: AppText.caption),
                        ],
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: MaterialLocalizations.of(
                      context,
                    ).closeButtonTooltip,
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded),
                    color: AppColors.textSecondary,
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: _kDesktopEdge),
            if (hasImage || a.body.isNotEmpty)
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 18, 24, 6),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (hasImage) ...[
                        ClipRRect(
                          borderRadius: BorderRadius.circular(12),
                          child: Image.network(
                            a.imageUrl!,
                            fit: BoxFit.cover,
                            errorBuilder: (_, _, _) => const SizedBox.shrink(),
                          ),
                        ),
                        if (a.body.isNotEmpty) const SizedBox(height: 16),
                      ],
                      if (a.body.isNotEmpty)
                        SelectableText(
                          a.body,
                          style: AppText.body.copyWith(
                            color: AppColors.textSecondary,
                            height: 1.45,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 14, 24, 20),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (a.actionLabel != null && a.actionUrl != null) ...[
                    _sheetButton(
                      context,
                      label: a.actionLabel!,
                      filled: false,
                      autofocus: false,
                      onTap: () {
                        Navigator.of(context).pop();
                        _openAction();
                      },
                    ),
                    const SizedBox(width: 10),
                  ],
                  _sheetButton(
                    context,
                    label: context.l10n.gotIt,
                    filled: true,
                    // Enter acknowledges, matching a desktop default button.
                    autofocus: true,
                    onTap: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Dialog button with settings-style 10px corners.
  Widget _sheetButton(
    BuildContext context, {
    required String label,
    required bool filled,
    required bool autofocus,
    required VoidCallback onTap,
  }) {
    final desktopShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(10),
    );
    return filled
        ? FilledButton(
            autofocus: autofocus,
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.accent,
              foregroundColor: Colors.white,
              shape: desktopShape,
            ),
            onPressed: onTap,
            child: Text(label),
          )
        : OutlinedButton(
            style: OutlinedButton.styleFrom(
              foregroundColor: AppColors.textPrimary,
              side: BorderSide(color: _kDesktopEdge),
              shape: desktopShape,
            ),
            onPressed: onTap,
            child: Text(label),
          );
  }
}
