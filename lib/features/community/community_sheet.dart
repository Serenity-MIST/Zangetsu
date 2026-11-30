import 'package:flutter/material.dart';
import 'package:watch_app/core/hive/safe_box.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/app_config.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_text.dart';
import '../../core/ui/desktop_settings_surface.dart' show GraphiteSettingsColors;

const _telegramUrl = 'https://t.me/ZangetsuStream';
const _discordUrl = kDiscordInviteUrl;
const _flagsBox = 'app_flags';
const _seenKey = 'communitySheetSeen';

/// One-time "join the community" bottom sheet, shown once per install (new and
/// existing users) on launch, then never again. Gated by its OWN Hive flag —
/// independent of the per-id announcement system, so future announcements still
/// show. Fire-and-forget; never throws (a welcome must not block startup).
Future<void> maybeShowCommunitySheet(BuildContext context) async {
  try {
    final box = Hive.isBoxOpen(_flagsBox)
        ? Hive.box(_flagsBox)
        : await openBoxSafely(_flagsBox);
    if (box.get(_seenKey) == true) return;
    if (!context.mounted) return;
    await showCommunitySheet(context);
    // Mark seen after it's shown; if the app is killed mid-sheet it may show
    // once more next launch — acceptable, and safer than never showing it.
    await box.put(_seenKey, true);
  } catch (_) {
    // Never break launch on the welcome sheet.
  }
}

/// Show the community sheet directly (bypasses the seen-flag) — e.g. a future
/// "Community" entry in Settings could reuse this.
///
/// Windows: a centred graphite dialog (Esc / click outside / X close it).
Future<void> showCommunitySheet(BuildContext context) {
  return showDialog<void>(
    context: context,
    useRootNavigator: true,
    barrierColor: Colors.black.withValues(alpha: 0.6),
    builder: (_) => const _CommunitySheet(),
  );
}

/// Graphite dialog surface and edge on Windows (matches the desktop settings
/// dialogs and the media info dialog).
// A getter (set-9) so it follows Pure black and custom backgrounds.
Color get _kDesktopSurface => GraphiteSettingsColors.dialog;
Color get _kDesktopEdge => GraphiteSettingsColors.dialogEdge;

/// Windows dialog presentation: no grab handle, a close button and
/// desktop-sized buttons.
class _CommunitySheet extends StatelessWidget {
  const _CommunitySheet();

  Future<void> _open(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      // A missing browser/app shouldn't crash — silently ignore.
    }
  }

  /// Bounded centred card with a header close button.
  @override
  Widget build(BuildContext context) {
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
        constraints: const BoxConstraints(maxWidth: 520),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 18, 14, 22),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(9),
                    decoration: BoxDecoration(
                      color: AppColors.accent.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      Icons.groups_rounded,
                      color: AppColors.accent,
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Text(
                      'Join the Zangetsu community',
                      style: AppText.headline.copyWith(
                        fontSize: 20,
                        color: AppColors.textPrimary,
                        fontWeight: FontWeight.w700,
                      ),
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
              // Body keeps clear of the close button's extra right inset.
              Padding(
                padding: const EdgeInsets.only(right: 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const SizedBox(height: 12),
                    Text(
                      'Updates, requests, and help — come say hi.',
                      style: AppText.body.copyWith(
                        color: AppColors.textSecondary,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 18),
                    Divider(height: 1, color: _kDesktopEdge),
                    const SizedBox(height: 18),
                    _linkButton(
                      context,
                      icon: Icons.send_rounded,
                      label: 'Telegram  ·  @ZangetsuStream',
                      color: const Color(0xFF229ED9),
                      url: _telegramUrl,
                    ),
                    const SizedBox(height: 10),
                    _linkButton(
                      context,
                      icon: Icons.forum_rounded,
                      label: 'Discord',
                      color: const Color(0xFF5865F2),
                      url: _discordUrl,
                    ),
                    const SizedBox(height: 12),
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: _laterButton(context),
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

  /// Desktop-height link button with the settings corner radius.
  Widget _linkButton(
    BuildContext context, {
    required IconData icon,
    required String label,
    required Color color,
    required String url,
  }) {
    return FilledButton.icon(
      style: FilledButton.styleFrom(
        backgroundColor: color,
        foregroundColor: Colors.white,
        minimumSize: const Size.fromHeight(44),
        alignment: AlignmentDirectional.centerStart,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
      onPressed: () {
        Navigator.of(context).pop();
        _open(url);
      },
      icon: Icon(icon),
      label: Text(label),
    );
  }

  /// "Maybe later" just closes the dialog.
  Widget _laterButton(BuildContext context) {
    return TextButton(
      onPressed: () => Navigator.of(context).pop(),
      child: Text(
        'Maybe later',
        style: AppText.body.copyWith(color: AppColors.textTertiary),
      ),
    );
  }
}
