// Windows picture-in-picture: the controls drawn over the video while the
// app window is the small floating video window (see
// DesktopWindow.enterPictureInPicture). Phone and TV never build this.
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import 'desktop_watch_page.dart' show desktopPlayerTip;

/// Hover controls for the Windows picture-in-picture window: "back to app"
/// and close in the top right corner, back / play-pause / forward in the
/// middle and an optional seek bar along the bottom.
///
/// The empty space between the buttons lets pointer events through, so the
/// video surface underneath still moves the window when it is dragged and
/// restores it on a double-click. Everything scales down with the window
/// (it can be resized down to 240x135).
class DesktopPipControls extends StatelessWidget {
  /// Creates the picture-in-picture controls; every action is required so
  /// the small window never shows a dead button.
  const DesktopPipControls({
    super.key,
    required this.visible,
    required this.playingStream,
    required this.initialPlaying,
    required this.onTogglePlay,
    required this.onSeekBy,
    required this.onBackToApp,
    required this.onClose,
    this.onInteract,
    this.seekBar,
    this.seekSeconds = 10,
  });

  /// Whether the controls are showing (the pointer moved over the window
  /// recently). Hidden controls ignore the pointer.
  final bool visible;

  /// Live playing state, for the play / pause icon.
  final Stream<bool> playingStream;

  /// Playing state before [playingStream] says anything.
  final bool initialPlaying;

  /// Play / pause.
  final VoidCallback onTogglePlay;

  /// Seeks by the given seconds (negative goes back).
  final ValueChanged<int> onSeekBy;

  /// Leaves picture-in-picture and brings the full app window back.
  final VoidCallback onBackToApp;

  /// Leaves picture-in-picture and closes the player.
  final VoidCallback onClose;

  /// Called after every button press, to keep the controls up.
  final VoidCallback? onInteract;

  /// The player's seek bar, laid along the bottom edge. Null leaves it out.
  final Widget? seekBar;

  /// How far the back / forward buttons jump, in seconds.
  final int seekSeconds;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AnimatedOpacity(
      opacity: visible ? 1 : 0,
      duration: Duration(milliseconds: visible ? 160 : 240),
      child: IgnorePointer(
        ignoring: !visible,
        child: LayoutBuilder(
          builder: (context, box) {
            // 1.0 at the default 480x270 window, smaller for tiny windows.
            final fit = math.min(box.maxWidth / 480, box.maxHeight / 270);
            final scale = fit.isFinite ? fit.clamp(0.62, 1.0) : 1.0;
            return Stack(
              children: [
                // Darkens the edges so white icons read on bright frames.
                // Ignores the pointer so a drag on it still moves the window.
                const Positioned.fill(
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Color(0x8C000000),
                            Color(0x00000000),
                            Color(0x00000000),
                            Color(0x99000000),
                          ],
                          stops: [0, 0.3, 0.65, 1],
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  top: 6,
                  right: 6,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _PipButton(
                        key: const ValueKey('pip-back-to-app'),
                        icon: Icons.open_in_full_rounded,
                        tooltip: l10n.restoreWithKey('Esc'),
                        size: 30 * scale,
                        onTap: _pressed(onBackToApp),
                      ),
                      SizedBox(width: 6 * scale),
                      _PipButton(
                        key: const ValueKey('pip-close'),
                        icon: Icons.close_rounded,
                        tooltip: l10n.close,
                        size: 30 * scale,
                        onTap: _pressed(onClose),
                      ),
                    ],
                  ),
                ),
                Center(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _PipButton(
                        key: const ValueKey('pip-rewind'),
                        icon: Icons.replay_10_rounded,
                        tooltip: l10n.rewind10Seconds,
                        size: 36 * scale,
                        onTap: _pressed(() => onSeekBy(-seekSeconds)),
                      ),
                      SizedBox(width: 14 * scale),
                      StreamBuilder<bool>(
                        stream: playingStream,
                        initialData: initialPlaying,
                        builder: (context, snap) {
                          final playing = snap.data ?? false;
                          return _PipButton(
                            key: const ValueKey('pip-play-pause'),
                            icon: playing
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            tooltip: desktopPlayerTip(
                              playing ? l10n.pause : l10n.play,
                              'player.playPause',
                            ),
                            size: 48 * scale,
                            onTap: _pressed(onTogglePlay),
                          );
                        },
                      ),
                      SizedBox(width: 14 * scale),
                      _PipButton(
                        key: const ValueKey('pip-forward'),
                        icon: Icons.forward_10_rounded,
                        tooltip: l10n.forward10Seconds,
                        size: 36 * scale,
                        onTap: _pressed(() => onSeekBy(seekSeconds)),
                      ),
                    ],
                  ),
                ),
                if (seekBar != null)
                  Positioned(left: 6, right: 6, bottom: 2, child: seekBar!),
              ],
            );
          },
        ),
      ),
    );
  }

  // Runs [action], then keeps the controls up.
  VoidCallback _pressed(VoidCallback action) => () {
    action();
    onInteract?.call();
  };
}

/// One round, translucent picture-in-picture button with a tooltip.
class _PipButton extends StatelessWidget {
  /// Creates a button [size] logical pixels across.
  const _PipButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.size,
    required this.onTap,
  });

  /// The glyph, drawn white at a little over half of [size].
  final IconData icon;

  /// Hover text (the action, with its key when it has one).
  final String tooltip;

  /// Diameter in logical pixels.
  final double size;

  /// What a click does.
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: tooltip,
    child: Material(
      color: Colors.black.withValues(alpha: 0.5),
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox.square(
          dimension: size,
          child: Icon(icon, color: Colors.white, size: size * 0.55),
        ),
      ),
    ),
  );
}
