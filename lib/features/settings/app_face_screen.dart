import 'package:flutter/material.dart';

import '../onboarding/bankai_splash.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_text.dart';
import '../../core/ui/settings_widgets.dart';
import '../../core/ui/desktop_settings_surface.dart';
import '../../core/ui/splash_style.dart';
import '../../l10n/l10n.dart';

/// The splash picker: the animation that plays while Zangetsu starts.
///
/// Windows has no launcher-icon switch and its Home always draws its own
/// hero, so of the phone page's three pickers (icon, splash, Home banner)
/// only the splash one exists here. Same stored id as before.
class AppFaceScreen extends StatefulWidget {
  const AppFaceScreen({super.key});

  @override
  State<AppFaceScreen> createState() => _AppFaceScreenState();
}

class _AppFaceScreenState extends State<AppFaceScreen>
    with SingleTickerProviderStateMixin {
  AnimationController? _desktopSplash;

  /// Created on first use by the splash preview.
  AnimationController get _desktopAnimation =>
      _desktopSplash ??= AnimationController(
        vsync: this,
        value: 1,
        duration: const Duration(milliseconds: 1600),
      );

  @override
  void dispose() {
    _desktopSplash?.dispose();
    super.dispose();
  }

  /// Preview once, without leaving idle repeating animations on a settings page.
  void _playDesktopSplash() {
    if (MediaQuery.disableAnimationsOf(context)) {
      _desktopAnimation.value = 1;
    } else {
      _desktopAnimation.forward(from: 0);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: settingsPageBackground(context),
      // Only the splash picker is shown, so the page is named for it,
      // matching the "Splash screen" row that opens it.
      appBar: settingsAppBar('Splash screen'),
      body: _desktopBody(),
    );
  }

  /// The splash picker with a live preview.
  Widget _desktopBody() {
    final splash = GraphiteSettingsPanel(
      margin: EdgeInsets.zero,
      children: [
        Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(context.l10n.splashStyle, style: AppText.headline),
              const SizedBox(height: 8),
              Text(
                '${context.l10n.splashStyleBlurb} Your choice plays the next '
                'time Zangetsu starts.',
                style: AppText.caption,
              ),
              const SizedBox(height: 16),
              Container(
                width: double.infinity,
                height: 150,
                decoration: BoxDecoration(
                  // The real splash paints the app background, so the preview
                  // does too (custom background and pure black included).
                  color: AppColors.bg,
                  border: Border.all(color: AppColors.hairline),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: AnimatedBuilder(
                  animation: _desktopAnimation,
                  builder: (context, _) {
                    final progress = MediaQuery.disableAnimationsOf(context)
                        ? 1.0
                        : _desktopAnimation.value;
                    return Center(
                      child: SplashStyle.selectedId == 'bankai'
                          ? BankaiSplash(progress: progress, size: 120)
                          : Opacity(
                              opacity: progress,
                              child: Image.asset(
                                'assets/icon/wordmark.png',
                                width: 220,
                                fit: BoxFit.contain,
                              ),
                            ),
                    );
                  },
                ),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                key: const ValueKey('desktop-splash-preview'),
                onPressed: _playDesktopSplash,
                icon: const Icon(Icons.play_arrow_rounded),
                label: const Text('Preview animation'),
              ),
            ],
          ),
        ),
        for (final option in SplashStyle.options)
          Semantics(
            checked: SplashStyle.selectedId == option.id,
            inMutuallyExclusiveGroup: true,
            child: GraphiteSettingsControl(
              key: ValueKey('desktop-splash-${option.id}'),
              icon: SplashStyle.selectedId == option.id
                  ? Icons.radio_button_checked_rounded
                  : Icons.radio_button_unchecked_rounded,
              title: option.label,
              subtitle: option.id == 'bankai'
                  ? 'Animated crest reveal'
                  : 'Animated wordmark reveal',
              onTap: () async {
                await SplashStyle.select(option.id);
                if (!mounted) return;
                setState(() {});
                _playDesktopSplash();
              },
            ),
          ),
      ],
    );
    // One panel, capped so the preview stays a sensible size at 1920 wide.
    return SingleChildScrollView(
      padding: const EdgeInsets.all(22),
      child: Align(
        alignment: AlignmentDirectional.topStart,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: splash,
        ),
      ),
    );
  }
}
