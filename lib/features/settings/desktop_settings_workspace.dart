import 'package:flutter/material.dart';

import '../../core/desktop/desktop_chrome_colors.dart';
import '../../core/desktop/desktop_shortcut_catalog.dart';
import '../../core/desktop/desktop_shortcuts.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_text.dart';
import '../../core/ui/desktop_hover.dart';
import '../../core/ui/desktop_settings_surface.dart';
import 'desktop_settings_icon.dart';

/// One real settings destination; selection never changes a preference value.
class DesktopSettingsDestination {
  const DesktopSettingsDestination({
    required this.id,
    required this.title,
    required this.icon,
    required this.onOpen,
  });

  final String id;
  final String title;
  final IconData icon;
  final VoidCallback onOpen;
}

/// Settings-only desktop frame based on the supplied graphite reference.
/// The content navigator is supplied by the owner so leaf pages stay inside
/// this frame. Narrow windows retain a labeled-by-tooltip icon rail.
///
/// Keyboard (set-3 / set-8): Ctrl+F or Ctrl+K focuses [search] from any
/// settings page, Ctrl+1..9 jump to the first nine sections, and Up / Down
/// move through the sidebar while it has focus.
class DesktopSettingsWorkspace extends StatefulWidget {
  const DesktopSettingsWorkspace({
    super.key,
    required this.title,
    required this.selectedId,
    required this.destinations,
    required this.onExit,
    required this.child,
    this.search,
    this.onSearchShortcut,
  });

  final String title;
  final String selectedId;
  final List<DesktopSettingsDestination> destinations;
  final VoidCallback onExit;
  final Widget child;

  /// set-3: the always-visible search box. Sits in the sidebar under the
  /// title; on a narrow window (icon rail) it sits above the page instead.
  final Widget? search;

  /// Ctrl+F / Ctrl+K (`settings.search`): focus [search].
  final VoidCallback? onSearchShortcut;

  @override
  State<DesktopSettingsWorkspace> createState() =>
      _DesktopSettingsWorkspaceState();
}

class _DesktopSettingsWorkspaceState extends State<DesktopSettingsWorkspace> {
  // One focus node per sidebar item, so arrow keys and Ctrl+number can move
  // keyboard focus along with the selection.
  final Map<String, FocusNode> _nodes = {};

  @override
  void initState() {
    super.initState();
    // Idempotent; makes the settings.* and app.section* keys resolvable even
    // when the prefs box (which normally registers them) was never opened.
    registerDefaultDesktopShortcuts();
    DesktopShortcuts.changes.addListener(_onShortcutsChanged);
  }

  @override
  void dispose() {
    DesktopShortcuts.changes.removeListener(_onShortcutsChanged);
    for (final node in _nodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  // Remapped keys take effect without leaving Settings.
  void _onShortcutsChanged() {
    if (mounted) setState(() {});
  }

  FocusNode _nodeFor(String id) =>
      _nodes.putIfAbsent(id, () => FocusNode(debugLabel: 'settings-nav-$id'));

  /// Opens the destination at [index] and moves keyboard focus onto it.
  void _openAt(int index) {
    final list = widget.destinations;
    if (index < 0 || index >= list.length) return;
    list[index].onOpen();
    _nodeFor(list[index].id).requestFocus();
  }

  /// set-8: Up / Down step through the sidebar from the selected (or focused)
  /// item; the content follows, like a list where selection follows focus.
  void _step(int delta) {
    final list = widget.destinations;
    if (list.isEmpty) return;
    var current = list.indexWhere((d) => _nodes[d.id]?.hasFocus ?? false);
    if (current < 0) {
      current = list.indexWhere((d) => d.id == widget.selectedId);
    }
    _openAt((current < 0 ? 0 : current + delta).clamp(0, list.length - 1));
  }

  /// Keys handled anywhere inside Settings.
  Map<ShortcutActivator, VoidCallback> _workspaceBindings() =>
      DesktopShortcuts.bindings({
        if (widget.onSearchShortcut != null)
          'settings.search': widget.onSearchShortcut!,
        // Ctrl+1..9 jump to sidebar sections while Settings has focus.
        for (var i = 1; i <= 9; i++) 'app.section$i': () => _openAt(i - 1),
      });

  /// Keys handled only while focus sits in the sidebar, so Up / Down keep
  /// scrolling and moving through rows on the pages themselves.
  Map<ShortcutActivator, VoidCallback> _sidebarBindings() =>
      DesktopShortcuts.bindings({
        'settings.nextSection': () => _step(1),
        'settings.previousSection': () => _step(-1),
      });

  // The frame, sidebar and content canvas follow Pure black / Background
  // colour; the rebuild scope re-runs every open settings page on a change so
  // the new background shows without leaving the page.
  @override
  Widget build(BuildContext context) => DesktopThemeRebuildScope(
    child: CallbackShortcuts(
      bindings: _workspaceBindings(),
      // Holds focus when nothing inside has it yet, so the shortcuts above
      // work as soon as Settings opens.
      child: Focus(
        autofocus: true,
        skipTraversal: true,
        debugLabel: 'desktop-settings-workspace',
        child: Builder(builder: _frame),
      ),
    ),
  );

  Widget _frame(BuildContext context) => Material(
    key: const ValueKey('desktop-settings-frame'),
    color: DesktopChrome.frame,
    child: LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 900;
        final search = widget.search;
        return Row(
          children: [
            Container(
              key: const ValueKey('desktop-settings-sidebar'),
              width: compact ? 76 : 236,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: DesktopChrome.sidebarGradient,
                ),
                border: Border(
                  right: BorderSide(color: DesktopChrome.sidebarEdge),
                ),
              ),
              child: Column(
                children: [
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      12,
                      22,
                      12,
                      search != null && !compact ? 12 : 20,
                    ),
                    child: Row(
                      children: [
                        IconButton(
                          tooltip: MaterialLocalizations.of(
                            context,
                          ).backButtonTooltip,
                          onPressed: widget.onExit,
                          icon: const Icon(Icons.arrow_back_rounded, size: 20),
                          color: AppColors.textSecondary,
                        ),
                        if (!compact) const SizedBox(width: 8),
                        if (!compact)
                          Expanded(
                            child: Text(
                              widget.title,
                              style: AppText.headline.copyWith(
                                fontSize: 25,
                                color: AppColors.textPrimary,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  // set-3: search stays in view above the sections, whatever
                  // page is open.
                  if (search != null && !compact) search,
                  Expanded(
                    child: CallbackShortcuts(
                      bindings: _sidebarBindings(),
                      child: FocusTraversalGroup(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          child: Column(
                            children: [
                              for (final destination in widget.destinations)
                                _WorkspaceDestination(
                                  destination: destination,
                                  selected:
                                      destination.id == widget.selectedId,
                                  compact: compact,
                                  focusNode: _nodeFor(destination.id),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: DesktopSettingsScope(
                child: Theme(
                  data: _contentTheme(context),
                  child: search != null && compact
                      // Narrow window: the rail has no room for a text box,
                      // so the search bar heads the content instead.
                      ? Column(
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 12),
                              child: search,
                            ),
                            Expanded(child: widget.child),
                          ],
                        )
                      : widget.child,
                ),
              ),
            ),
          ],
        );
      },
    ),
  );

  /// Form and dialog chrome for the settings navigator. Scoped here so
  /// controllers, validation and device settings remain with their owners.
  /// set-9: every colour derives from the frame (see GraphiteSettingsColors).
  ThemeData _contentTheme(BuildContext context) {
    final edge = GraphiteSettingsColors.dialogEdge;
    final error = Theme.of(context).colorScheme.error;
    return Theme.of(context).copyWith(
      scaffoldBackgroundColor: DesktopChrome.frame,
      canvasColor: DesktopChrome.frame,
      dividerColor: GraphiteSettingsColors.panelEdge,
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: GraphiteSettingsColors.inputFill,
        hoverColor: GraphiteSettingsColors.inputHover,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 16,
        ),
        labelStyle: AppText.body.copyWith(color: AppColors.textSecondary),
        hintStyle: AppText.caption.copyWith(color: AppColors.textTertiary),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: edge),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: AppColors.accent, width: 1.5),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: error),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: error, width: 1.5),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: GraphiteSettingsColors.dialog,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: GraphiteSettingsColors.dialog,
        showDragHandle: false,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      ),
    );
  }
}

/// Sidebar selection uses a red edge, not a second app-wide navigation dock.
class _WorkspaceDestination extends StatefulWidget {
  const _WorkspaceDestination({
    required this.destination,
    required this.selected,
    required this.compact,
    required this.focusNode,
  });

  final DesktopSettingsDestination destination;
  final bool selected;
  final bool compact;
  final FocusNode focusNode;

  @override
  State<_WorkspaceDestination> createState() => _WorkspaceDestinationState();
}

/// Keyboard focus remains visible independently of the pointer hover state.
class _WorkspaceDestinationState extends State<_WorkspaceDestination> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) => DesktopFocusVisibilityBuilder(
    builder: (context, showFocus) => _item(context, showFocus),
  );

  /// The sidebar item. On Windows (desktop_hover.dart) hover switches at once
  /// and the fill is the only hover layer, with the InkWell's shade folded
  /// in so the lit colour stays the same; before, the 180 ms fill fade plus
  /// the InkWell's 50 ms shade left the item the mouse had left still lit.
  /// A clicked item keeps keyboard focus (for Up / Down) but no longer
  /// stays lit from that focus after mouse use, which showed two lit items
  /// once another page was opened some other way. Elsewhere it is unchanged.
  Widget _item(BuildContext context, bool showFocus) {
    final focusLit = _focused && showFocus;
    final active = widget.selected || _hovered || focusLit;
    final destination = widget.destination;
    final base = DesktopChrome.selectedFill(AppColors.accent, strength: .1);
    final content = AnimatedContainer(
      duration: desktopHoverDuration(
        context,
        const Duration(milliseconds: 180),
      ),
      margin: const EdgeInsets.only(bottom: 6),
      decoration: BoxDecoration(
        // Accent-tinted over the frame, so it follows accent and background.
        color: !active
            ? Colors.transparent
            : desktopHoverInstant
            ? desktopFoldedHoverFill(
                context,
                base,
                hovered: _hovered,
                focused: focusLit,
              )
            : base,
        borderRadius: BorderRadius.circular(14),
        border: Border(
          left: BorderSide(
            color: widget.selected ? AppColors.accent : Colors.transparent,
            width: 3,
          ),
        ),
      ),
      child: Semantics(
        label: widget.compact ? destination.title : null,
        selected: widget.selected,
        button: true,
        child: InkWell(
          key: ValueKey('desktop-nav-${destination.id}'),
          focusNode: widget.focusNode,
          onTap: () {
            // A clicked item takes keyboard focus (as in Windows Settings),
            // so Up / Down continue from it.
            widget.focusNode.requestFocus();
            destination.onOpen();
          },
          onHover: (value) => setState(() => _hovered = value),
          onFocusChange: (value) => setState(() => _focused = value),
          // Windows: the item fill is the only hover/focus layer.
          hoverColor: desktopInkHoverColor,
          focusColor: desktopInkFocusColor,
          hoverDuration: desktopInkHoverDuration,
          borderRadius: BorderRadius.circular(14),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: widget.compact ? 13 : 18,
              vertical: 15,
            ),
            child: Row(
              children: [
                DesktopSettingsIcon(
                  section: destination.id,
                  fallback: destination.icon,
                  color: widget.selected
                      ? AppColors.accent
                      : AppColors.textSecondary,
                  size: 22,
                ),
                if (!widget.compact) ...[
                  const SizedBox(width: 16),
                  Expanded(
                    child: Text(
                      destination.title,
                      style: AppText.body.copyWith(
                        color: AppColors.textPrimary,
                        fontWeight: widget.selected
                            ? FontWeight.w600
                            : FontWeight.w400,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    return widget.compact
        ? Tooltip(
            message: destination.title,
            excludeFromSemantics: true,
            child: content,
          )
        : content;
  }
}

/// Keeps page content that is not a settings panel (a page's big title, a
/// search box, the profile card) in the same column as the panels: left
/// aligned, 22px in from the page edge, no wider than
/// [kDesktopSettingsContentMaxWidth]. Panels place themselves the same way.
class DesktopSettingsColumn extends StatelessWidget {
  const DesktopSettingsColumn({super.key, required this.child});

  final Widget child;

  /// The panels' own side margin (GraphiteSettingsPanel.margin).
  static const double _margin = 22;

  @override
  Widget build(BuildContext context) => Align(
    alignment: AlignmentDirectional.topStart,
    // Inside a scrolling column the height must follow the child.
    heightFactor: 1,
    child: ConstrainedBox(
      constraints: const BoxConstraints(
        maxWidth: kDesktopSettingsContentMaxWidth + 2 * _margin,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: _margin),
        child: SizedBox(width: double.infinity, child: child),
      ),
    ),
  );
}

/// A row's current value and chevron at the right edge of the row, in the
/// style the Reader page uses. A value too long for its share of the row
/// wraps and, past three lines, ends in an ellipsis, so it never overflows.
class DesktopSettingsValue extends StatelessWidget {
  const DesktopSettingsValue(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Flexible(
        child: Text(
          text,
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.end,
          style: AppText.caption.copyWith(color: AppColors.textSecondary),
        ),
      ),
      const SizedBox(width: 6),
      const Icon(
        Icons.chevron_right_rounded,
        color: AppColors.textTertiary,
        size: 20,
      ),
    ],
  );
}

/// A row of a settings section page or of the search results. It is the same
/// row the pages below use, so icons, titles, values and switches stand in the
/// same columns everywhere; trailing values remain supplied by their actual
/// state owner.
class DesktopSettingsAction extends StatelessWidget {
  const DesktopSettingsAction({
    super.key,
    required this.title,
    required this.icon,
    this.subtitle,
    this.trailing,
    this.onTap,
  });

  final String title;
  final String? subtitle;
  final IconData icon;
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => GraphiteSettingsControl(
    icon: icon,
    title: title,
    subtitle: subtitle,
    trailing: trailing,
    onTap: onTap,
  );
}
