import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_text.dart';

import 'sources_desktop_kit.dart';
import '../../l10n/l10n.dart';

// Re-exported so the provider screens' part files can use the Windows
// helpers without new imports in parent libraries this group does not own.
export 'sources_desktop_kit.dart';

/// Whether an extension/plugin row matches a search [query].
///
/// Case-insensitive substring on [name]; a query that exactly equals the
/// row's [lang] code (e.g. "en", "id") also matches. An empty/blank query
/// matches everything.
bool sourceSearchMatches(String query, String name, [String? lang]) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return true;
  if (name.toLowerCase().contains(q)) return true;
  return lang != null && lang.trim().toLowerCase() == q;
}

/// The shared search box used by the provider screens.
///
/// Purely presentational: the owning screen holds the [controller] and
/// rebuilds itself from [onChanged].
///
/// It joins (src-13 A) the screen's [DesktopSourcesKeys], so Ctrl+F
/// focuses it, and Esc inside it clears the text first, then goes back.
class SourcesSearchField extends StatefulWidget {
  const SourcesSearchField({
    super.key,
    required this.controller,
    required this.onChanged,
    this.hint = 'Search extensions',
    this.focusNode,
  });

  final TextEditingController controller;
  final ValueChanged<String> onChanged;
  final String hint;

  /// Optional focus node owned by the screen (src-13), so it can focus the
  /// field directly (e.g. Ctrl+F). A [DesktopSourcesKeys] scope's node
  /// still comes first, so the shared Ctrl+F keeps working; when null the
  /// field behaves exactly as before.
  final FocusNode? focusNode;

  @override
  State<SourcesSearchField> createState() => _SourcesSearchFieldState();
}

class _SourcesSearchFieldState extends State<SourcesSearchField> {
  /// The screen keys this field is attached to, if any.
  DesktopSourcesKeysState? _keys;

  /// Focus node used when no screen keys scope provides one.
  FocusNode? _ownFocus;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // desktopPanelsEnabled is always true on Windows, so the old early
    // return for phone/TV is gone.
    final keys = DesktopSourcesKeys.maybeOf(context);
    if (keys == _keys) return;
    _keys?.detachSearch(widget.controller);
    _keys = keys?..attachSearch(widget.controller, widget.onChanged);
  }

  @override
  void didUpdateWidget(SourcesSearchField oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Re-attach so Esc / Ctrl+F act on the current controller and callback.
    if (_keys != null &&
        (oldWidget.controller != widget.controller ||
            oldWidget.onChanged != widget.onChanged)) {
      _keys!
        ..detachSearch(oldWidget.controller)
        ..attachSearch(widget.controller, widget.onChanged);
    }
  }

  @override
  void dispose() {
    _keys?.detachSearch(widget.controller);
    _ownFocus?.dispose();
    super.dispose();
  }

  /// Esc inside the field: clear the text, else leave the screen.
  KeyEventResult _onDesktopKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape) {
      return KeyEventResult.ignored;
    }
    if (widget.controller.text.isNotEmpty) {
      widget.controller.clear();
      widget.onChanged('');
    } else {
      node.unfocus();
      Navigator.of(context).maybePop();
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final onChanged = widget.onChanged;
    // Windows always uses the compact 12px field (the phone pill and the
    // TV field were removed).
    final decoration = InputDecoration(
      // The shortcut hint teaches Ctrl+F.
      // Key names stay as printed on the keyboard.
      hintText: '${widget.hint} (Ctrl+F)',
      hintStyle: AppText.body.copyWith(color: AppColors.textSecondary),
      prefixIcon: const Icon(
        Icons.search,
        color: AppColors.textSecondary,
        size: 20,
      ),
      suffixIcon: controller.text.isEmpty
          ? null
          : Focus(
              // Keep the clear button out of keyboard traversal; it stays
              // mouse-clickable.
              canRequestFocus: false,
              skipTraversal: true,
              child: IconButton(
                // Icon-only button needs a hover label (src-13 B).
                tooltip: context.l10n.clearSearchEsc,
                icon: const Icon(
                  Icons.close,
                  color: AppColors.textSecondary,
                  size: 18,
                ),
                onPressed: () {
                  controller.clear();
                  onChanged('');
                },
              ),
            ),
      isDense: true,
      filled: true,
      fillColor: AppColors.surface,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide.none,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: AppColors.accent, width: 1.5),
      ),
    );

    return Focus(
      // Only listens for Esc; the TextField keeps its own focus node.
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _onDesktopKey,
      child: TextField(
        controller: controller,
        // The keys scope's node wins so its Ctrl+F always reaches this
        // field; a screen's own node is used only outside such a scope.
        focusNode: _keys?.searchFocus ??
            widget.focusNode ??
            (_ownFocus ??= FocusNode()),
        onChanged: onChanged,
        style: AppText.body,
        cursorColor: AppColors.accent,
        decoration: decoration,
      ),
    );
  }
}
