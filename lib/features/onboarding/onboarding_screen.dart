import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/ui/splash_style.dart';
import 'bankai_splash.dart';
import 'package:hive/hive.dart';

import '../../core/state/active_source_cubit.dart';
import '../../core/theme/app_colors.dart';
import 'desktop_sources_onboarding.dart';

/// First-run flag, stored in the shared 'app_prefs' Hive box (opened during
/// [initDependencies]). True once the user has completed onboarding.
bool isOnboarded() {
  if (!Hive.isBoxOpen(ActiveSourceCubit.boxName)) return false;
  return Hive.box(
        ActiveSourceCubit.boxName,
      ).get('onboarded', defaultValue: false)
      as bool;
}

Future<void> _markOnboarded() =>
    Hive.box(ActiveSourceCubit.boxName).put('onboarded', true);

/// [_markOnboarded] that never throws: a failed write must not trap anyone
/// on the first-run screen (worst case it shows once more next launch).
Future<void> _markOnboardedSafely() async {
  try {
    await _markOnboarded();
  } catch (e) {
    debugPrint('[onboarding] could not save the done flag: $e');
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Splash — shown while initDependencies() runs.
// ─────────────────────────────────────────────────────────────────────────────

class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1600),
  )..forward();

  // Glow eases in; the wordmark fades in and "draws" left→right (wipe reveal)
  // while settling up to full scale; the loader appears last.
  late final Animation<double> _glow = CurvedAnimation(
    parent: _c,
    curve: const Interval(0.0, 0.55, curve: Curves.easeOut),
  );
  late final Animation<double> _fade = CurvedAnimation(
    parent: _c,
    curve: const Interval(0.12, 0.5, curve: Curves.easeOut),
  );
  late final Animation<double> _reveal = CurvedAnimation(
    parent: _c,
    curve: const Interval(0.12, 1.0, curve: Curves.easeOutCubic),
  );

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  /// Read once, at the start of the animation — the picker writes the box, and
  /// re-reading mid-build would let a change take effect halfway through a run.
  late final bool _bankai = SplashStyle.selectedId == 'bankai';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      body: AnimatedBuilder(
        animation: _c,
        builder: (context, _) {
          // The mark being cut in, driven by the same controller — one ticker
          // either way, so picking it costs nothing the wordmark did not.
          if (_bankai) {
            return Center(
              child: LayoutBuilder(
                builder: (context, box) => BankaiSplash(
                  progress: _c.value,
                  size: math.min(box.maxWidth * 0.62, 320),
                ),
              ),
            );
          }
          final r = _reveal.value;
          return Stack(
            children: [
              // Soft coral glow behind the wordmark — echoes the logo's circle.
              Center(
                child: Opacity(
                  opacity: _glow.value,
                  child: Container(
                    width: 460,
                    height: 460,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: RadialGradient(
                        colors: [
                          AppColors.accent.withValues(alpha: 0.18),
                          AppColors.accent.withValues(alpha: 0.05),
                          Colors.transparent,
                        ],
                        stops: const [0.0, 0.45, 1.0],
                      ),
                    ),
                  ),
                ),
              ),
              // Wordmark — wipe reveal (left→right) + fade + slight scale settle.
              Center(
                child: FractionallySizedBox(
                  widthFactor: 0.62,
                  child: Opacity(
                    opacity: _fade.value,
                    child: Transform.scale(
                      scale: 0.94 + 0.06 * r,
                      child: ShaderMask(
                        blendMode: BlendMode.dstIn,
                        shaderCallback: (rect) => LinearGradient(
                          begin: Alignment.centerLeft,
                          end: Alignment.centerRight,
                          colors: const [
                            Colors.white,
                            Colors.white,
                            Colors.transparent,
                          ],
                          stops: [
                            0.0,
                            (r - 0.07).clamp(0.0, 1.0),
                            r.clamp(0.0001, 1.0),
                          ],
                        ).createShader(rect),
                        child: Image.asset(
                          'assets/icon/wordmark.png',
                          fit: BoxFit.contain,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Onboarding — first launch. On Windows the sources introduction
// ([DesktopSourcesOnboarding]), then the profile
// picker and the app via [onDone]. Nothing here downloads or installs anything.
// ─────────────────────────────────────────────────────────────────────────────

class OnboardingScreen extends StatefulWidget {
  const OnboardingScreen({
    super.key,
    required this.onDone,
    this.replay = false,
  });

  /// Called once setup completes — the boot gate then shows the profile
  /// picker and the app.
  final VoidCallback onDone;

  /// Opened from Settings → How it works: runs the same screens again
  /// (the Windows introduction ignores it; kept for callers).
  final bool replay;

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

/// Windows always runs its own first run: the three-page sources
/// introduction ending in "Add sources now" / "I'll do it later". The poster
/// wall / account flow and the TV layout never run on Windows, so they are gone.
class _OnboardingScreenState extends State<OnboardingScreen> {
  @override
  Widget build(BuildContext context) {
    return DesktopSourcesOnboarding(
      onDone: widget.onDone,
      markOnboarded: _markOnboardedSafely,
    );
  }
}
