import 'package:flutter/material.dart';

import '../theme/app_colors.dart';

/// Gives [SegmentedButton] choices a TV look that reads from the couch: the
/// picked option is filled with the accent colour, and the option the D-pad is
/// on turns white, like the tabs at the top of Home. Material's own focus tint
/// is close to its selected tint, so the two could not be told apart.
class TvChoiceTheme extends StatelessWidget {
  const TvChoiceTheme({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final onAccent = AppColors.accent.computeLuminance() > .4
        ? Colors.black
        : Colors.white;
    return Theme(
      data: Theme.of(context).copyWith(
        segmentedButtonTheme: SegmentedButtonThemeData(
          style: ButtonStyle(
            backgroundColor: WidgetStateProperty.resolveWith((states) {
              if (states.contains(WidgetState.focused)) return Colors.white;
              if (states.contains(WidgetState.selected)) {
                return AppColors.accent;
              }
              return Colors.transparent;
            }),
            foregroundColor: WidgetStateProperty.resolveWith((states) {
              if (states.contains(WidgetState.focused)) return Colors.black;
              if (states.contains(WidgetState.selected)) return onAccent;
              return AppColors.textSecondary;
            }),
            // The fill already marks focus; a tint on top would grey it.
            overlayColor: const WidgetStatePropertyAll(Colors.transparent),
          ),
        ),
      ),
      child: child,
    );
  }
}
