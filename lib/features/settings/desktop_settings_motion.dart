import 'package:flutter/material.dart';

import '../../core/ui/desktop_hover.dart';

/// Shared desktop hover/focus motion without changing surrounding layout.
///
/// A transform keeps neighboring controls stationary. Focus mirrors hover so
/// keyboard users get the same feedback; reduced-motion users get no movement.
class DesktopSettingsMotion extends StatefulWidget {
  const DesktopSettingsMotion({super.key, required this.child});

  final Widget child;

  @override
  State<DesktopSettingsMotion> createState() => _DesktopSettingsMotionState();
}

/// Tracks pointer and descendant focus independently to avoid a hover exit
/// removing the feedback while the control still has keyboard focus.
class _DesktopSettingsMotionState extends State<DesktopSettingsMotion> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) => DesktopFocusVisibilityBuilder(
    builder: (context, showFocus) => _motion(context, showFocus),
  );

  /// The lift. On Windows (desktop_hover.dart) it switches at once, so the
  /// card the mouse left does not keep sinking back for 180 ms next to the
  /// one being lifted, and focus lifts it only after keyboard use (a card
  /// focused once no longer stays lifted while the mouse is elsewhere).
  /// Phone, TV and iOS keep the 180 ms motion.
  Widget _motion(BuildContext context, bool showFocus) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    final highlighted = !reduced && (_hovered || (_focused && showFocus));
    final duration = desktopHoverDuration(
      context,
      const Duration(milliseconds: 180),
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onFocusChange: (value) => setState(() => _focused = value),
        child: AnimatedSlide(
          offset: highlighted ? const Offset(0, -0.015) : Offset.zero,
          duration: duration,
          curve: Curves.easeOutCubic,
          child: AnimatedScale(
            scale: highlighted ? 1.015 : 1,
            duration: duration,
            curve: Curves.easeOutCubic,
            child: widget.child,
          ),
        ),
      ),
    );
  }
}
