import 'package:flutter/material.dart';

import '../../core/models/watch_status.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_text.dart';
import '../../core/ui/desktop_settings_surface.dart'
    show GraphiteSettingsColors;
import '../../l10n/l10n.dart';
import 'library_filter.dart';

/// Lets the user put My List's tabs (All, Watching, Completed...) in their own
/// order. Drag by the handle, or use the arrows (focusable, so a TV remote
/// works too).
class ArrangeTabsScreen extends StatefulWidget {
  const ArrangeTabsScreen({super.key, required this.reading});

  /// Whether the tabs are named for reading (manga / novels) or watching.
  final bool reading;

  @override
  State<ArrangeTabsScreen> createState() => _ArrangeTabsScreenState();
}

/// State of [ArrangeTabsScreen]: the order being edited.
class _ArrangeTabsScreenState extends State<ArrangeTabsScreen> {
  final List<String> _ids = LibraryTabPrefs.order;

  /// Saves the order and closes the page.
  Future<void> _done() async {
    await LibraryTabPrefs.save(_ids);
    if (mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(context.l10n.arrangeTabs),
      actions: [TextButton(onPressed: _done, child: Text(context.l10n.done))],
    ),
    body: _ArrangeTabsList(
      ids: _ids,
      reading: widget.reading,
      onChanged: () => setState(() {}),
    ),
  );
}

/// Windows: the same tab arranging as [ArrangeTabsScreen], drawn as a
/// graphite settings dialog (the Windows style) instead of a full page.
/// Saves the order on Done; Cancel leaves it as it was.
Future<void> showArrangeTabsDialog(
  BuildContext context, {
  required bool reading,
}) async {
  final ids = LibraryTabPrefs.order;
  final saved = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      backgroundColor: GraphiteSettingsColors.dialog,
      surfaceTintColor: Colors.transparent,
      constraints: const BoxConstraints(maxWidth: 420),
      insetPadding: const EdgeInsets.all(24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: GraphiteSettingsColors.dialogEdge),
      ),
      title: Text(
        dialogContext.l10n.arrangeTabs,
        style: AppText.headline.copyWith(fontSize: 23),
      ),
      content: SizedBox(
        width: 360,
        // Tall enough for every tab without growing past small windows.
        height: 360,
        child: StatefulBuilder(
          builder: (context, setState) => _ArrangeTabsList(
            ids: ids,
            reading: reading,
            onChanged: () => setState(() {}),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: Text(dialogContext.l10n.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          style: FilledButton.styleFrom(
            backgroundColor: AppColors.accent,
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
          child: Text(dialogContext.l10n.done),
        ),
      ],
    ),
  );
  if (saved == true) await LibraryTabPrefs.save(ids);
}

/// The reorderable tab list shared by the phone page and the Windows dialog.
/// Moves happen in [ids] in place; [onChanged] redraws the owner.
class _ArrangeTabsList extends StatelessWidget {
  const _ArrangeTabsList({
    required this.ids,
    required this.reading,
    required this.onChanged,
  });

  /// The tab ids in their current order (edited in place).
  final List<String> ids;

  /// Whether the tabs are named for reading or watching.
  final bool reading;

  /// Called after a move so the owner rebuilds.
  final VoidCallback onChanged;

  /// The tab's visible name.
  String _label(BuildContext context, String id) => id == 'all'
      ? context.l10n.all
      : shortLabelFor(
          WatchStatus.values.firstWhere((s) => 'status:${s.name}' == id),
          reading: reading,
        );

  /// Moves the tab at [from] to [to] (ignored when [to] is out of range).
  void _move(int from, int to) {
    if (to < 0 || to >= ids.length) return;
    ids.insert(to, ids.removeAt(from));
    onChanged();
  }

  @override
  Widget build(BuildContext context) => ReorderableListView.builder(
    buildDefaultDragHandles: false,
    itemCount: ids.length,
    onReorderItem: _move,
    itemBuilder: (context, i) => ListTile(
      key: ValueKey(ids[i]),
      title: Text(_label(context, ids[i])),
      leading: ReorderableDragStartListener(
        index: i,
        child: const Icon(Icons.drag_handle_rounded),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: context.l10n.moveUp,
            icon: const Icon(Icons.keyboard_arrow_up_rounded),
            onPressed: i == 0 ? null : () => _move(i, i - 1),
          ),
          IconButton(
            tooltip: context.l10n.moveDown,
            icon: const Icon(Icons.keyboard_arrow_down_rounded),
            onPressed: i == ids.length - 1 ? null : () => _move(i, i + 1),
          ),
        ],
      ),
    ),
  );
}
