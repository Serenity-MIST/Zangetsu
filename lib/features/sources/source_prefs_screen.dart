import 'package:flutter/material.dart';

import '../../core/desktop/desktop_dialogs.dart';
import '../../core/ui/desktop_settings_surface.dart';
import '../../core/models/source_pref.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_text.dart';
import '../../core/ui/app_toast.dart';
import '../../core/ui/settings_widgets.dart';
import '../../l10n/l10n.dart';
import 'sources_desktop_kit.dart' show DesktopProviderScope;

/// An Aniyomi/Mihon source's own settings, drawn by us.
///
/// These used to open the extension's native preference screen, which lands in
/// its own task (a second card in recents) and is themed by Android rather than
/// by the app. The settings themselves are just typed data — see
/// `SourcePrefsCodec` on the native side — so nothing is lost by drawing them
/// here, and everything about them now matches the rest of the app.
///
/// [prefs] is read before this screen is pushed. Rows of a kind we cannot draw
/// are left out here and reached through [onOpenNative] instead, so an odd
/// setting is never invisible AND unreachable. [write] applies one change
/// through the source's own change listener and answers whether it stuck.
class SourcePrefsScreen extends StatefulWidget {
  const SourcePrefsScreen({
    super.key,
    required this.title,
    required this.prefs,
    required this.write,
    this.onOpenNative,
  });

  final String title;
  final List<SourcePref> prefs;
  final Future<bool> Function(String key, Object? value) write;

  /// Opens the extension's own screen. Set only when [prefs] holds a kind this
  /// screen cannot draw; null when there is nothing left over to go there for.
  final Future<void> Function()? onOpenNative;

  @override
  State<SourcePrefsScreen> createState() => _SourcePrefsScreenState();
}

class _SourcePrefsScreenState extends State<SourcePrefsScreen> {
  // Undrawable rows never reach the list; they are what [onOpenNative] is for.
  late List<SourcePref> _prefs = widget.prefs.where((p) => p.drawable).toList();

  /// Apply [value] to the pref at [i], keeping the screen honest: the row only
  /// moves once the source has accepted the change. A source that refuses (its
  /// listener returns false) would otherwise leave a switch showing a state it
  /// never took.
  Future<void> _set(int i, Object? value) async {
    final p = _prefs[i];
    final ok = await widget.write(p.key, value);
    if (!mounted) return;
    if (!ok) {
      showAppToast(context, context.l10n.somethingWentWrong);
      return;
    }
    setState(() {
      _prefs = [..._prefs]
        ..[i] = SourcePref(
          key: p.key,
          type: p.type,
          title: p.title,
          summary: p.summary,
          value: value,
          entries: p.entries,
          values: p.values,
        );
    });
  }

  Future<void> _pickOne(int i) async {
    final p = _prefs[i];
    // Windows: the shared desktop choice dialog instead of a phone bottom
    // sheet (src-7 A), searchable when the list is long.
    final picked = await showDesktopChoiceDialog<String>(
      context,
      title: p.title,
      description: p.summary.isEmpty ? null : p.summary,
      options: [
        for (var j = 0; j < p.entries.length; j++)
          (p.values[j], p.entries[j]),
      ],
      current: p.asText,
      searchable: p.entries.length > 8,
    );
    if (picked != null) await _set(i, picked);
  }

  Future<void> _pickMany(int i) async {
    final p = _prefs[i];
    final chosen = {...p.asList};
    // Windows: the graphite multi-choice dialog used by the app's own
    // desktop settings (src-7 A). It saves on close like those do, and
    // writes the whole set once, only when something changed.
    final before = {...chosen};
    await showGraphiteSettingsMultiChoice<String>(
      context,
      title: p.title,
      description: p.summary,
      options: [
        for (var j = 0; j < p.entries.length; j++)
          (p.values[j], p.entries[j]),
      ],
      selected: chosen,
    );
    if (!mounted) return;
    final changed =
        before.length != chosen.length || !before.containsAll(chosen);
    if (changed) {
      // Keep the source's own order rather than tap order.
      await _set(i, [
        for (final v in p.values)
          if (chosen.contains(v)) v,
      ]);
    }
  }

  Future<void> _editText(int i) async {
    final p = _prefs[i];
    final controller = TextEditingController(text: p.asText);
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: Text(p.title, style: AppText.headline),
        // Windows never runs the TV text field, so this is always a plain
        // TextField.
        content: TextField(
          controller: controller,
          autofocus: true,
          style: AppText.body.copyWith(color: AppColors.textPrimary),
          decoration: InputDecoration(hintText: p.summary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(context.l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(context.l10n.save),
          ),
        ],
      ),
    );
    if (saved == true) await _set(i, controller.text);
  }

  @override
  Widget build(BuildContext context) {
    // Windows: desktop settings header from any entry point (src-3 A).
    return DesktopProviderScope(child: _scaffold());
  }

  Widget _scaffold() {
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: settingsAppBar(widget.title),
      body: ListView(
        padding: const EdgeInsets.only(top: 8, bottom: 24),
        children: [
          SettingsCard(
            children: [for (var i = 0; i < _prefs.length; i++) _row(i)],
          ),
          if (widget.onOpenNative != null) ...[
            SettingsSectionLabel(context.l10n.otherSettings),
            SettingsCard(
              children: [
                SettingsTile(
                  icon: Icons.open_in_new_rounded,
                  title: context.l10n.otherSettings,
                  subtitle: context.l10n.otherSettingsSubtitle,
                  subtitleMaxLines: null,
                  onTap: () => widget.onOpenNative!(),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _row(int i) {
    final p = _prefs[i];
    // A source's summary is often the whole explanation, so let it wrap rather
    // than cutting it at one line the way a normal settings row does.
    switch (p.type) {
      case SourcePrefType.switchToggle:
      case SourcePrefType.checkbox:
        return SettingsTile(
          icon: Icons.tune_rounded,
          title: p.title,
          subtitle: p.summary.isEmpty ? null : p.summary,
          subtitleMaxLines: null,
          autofocus: i == 0,
          trailing: Switch.adaptive(
            value: p.asBool,
            activeThumbColor: AppColors.accent,
            onChanged: (v) => _set(i, v),
          ),
          onTap: () => _set(i, !p.asBool),
        );
      case SourcePrefType.list:
        return SettingsTile(
          icon: Icons.list_rounded,
          title: p.title,
          subtitle: p.selectedEntry.isNotEmpty
              ? p.selectedEntry
              : (p.summary.isEmpty ? null : p.summary),
          autofocus: i == 0,
          onTap: () => _pickOne(i),
        );
      case SourcePrefType.multi:
        return SettingsTile(
          icon: Icons.checklist_rounded,
          title: p.title,
          subtitle: p.asList.isEmpty
              ? (p.summary.isEmpty ? null : p.summary)
              : p.asList.length.toString(),
          autofocus: i == 0,
          onTap: () => _pickMany(i),
        );
      case SourcePrefType.text:
        return SettingsTile(
          icon: Icons.edit_rounded,
          title: p.title,
          subtitle: p.asText.isEmpty
              ? (p.summary.isEmpty ? null : p.summary)
              : p.asText,
          autofocus: i == 0,
          onTap: () => _editText(i),
        );
      // Filtered out of [_prefs] above; the switch stays exhaustive so a new
      // kind added later is a compile error rather than a blank row.
      case SourcePrefType.unknown:
        return const SizedBox.shrink();
    }
  }
}
