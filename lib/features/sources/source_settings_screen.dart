import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/di/injector.dart';
import '../../core/models/provider_setting_schema.dart';
import '../../core/provider/cloudstream_provider.dart';
import '../../core/provider/provider_manager.dart';
import '../../core/provider/provider_registry.dart';
import '../../core/repository/provider_settings_repository.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_text.dart';
import '../../core/ui/settings_widgets.dart';
import '../../core/ui/desktop_settings_surface.dart';
import '../../core/ui/states.dart';
import 'sources_desktop_kit.dart' show DesktopProviderScope;
import '../../l10n/l10n.dart';

/// Generic per-provider settings form rendered from the provider's
/// `getSettings()` schema. The composite `(repoUrl, sourceId)` key keeps
/// settings independent across repos that publish the same sourceId.
class SourceSettingsScreen extends StatefulWidget {
  const SourceSettingsScreen({
    super.key,
    required this.sourceId,
    required this.repoUrl,
    this.displayName,
  });

  final String sourceId;
  final String repoUrl;

  /// Optional pre-fetched pretty name for the AppBar title.
  final String? displayName;

  @override
  State<SourceSettingsScreen> createState() => _SourceSettingsScreenState();
}

class _SourceSettingsScreenState extends State<SourceSettingsScreen> {
  late Future<List<ProviderSettingSchema>?> _schemaFuture;
  // Whether the underlying CloudStream plugin exposes its OWN settings UI
  // (separate from our app-side schema settings). Always false for non-CS.
  late Future<bool> _nativeSettingsFuture;
  Map<String, dynamic> _values = <String, dynamic>{};
  int _textResetRevision = 0;

  /// The bare CloudStream api name for this source (`cs:AnimePahe` → `AnimePahe`),
  /// or null when this isn't a CloudStream source.
  String? get _csApiName =>
      widget.sourceId.startsWith('cs:') ? widget.sourceId.substring(3) : null;

  // One debounce timer per text field so typing in two boxes back to
  // back doesn't cancel each other's pending save.
  final Map<String, Timer> _textDebounce = {};

  ProviderSettingsRepository get _repo => sl<ProviderSettingsRepository>();
  ProviderManager get _manager => sl<ProviderManager>();
  String get _key =>
      ProviderRegistry.providerKey(widget.repoUrl, widget.sourceId);

  @override
  void initState() {
    super.initState();
    _schemaFuture = _loadSchema();
    final api = _csApiName;
    _nativeSettingsFuture = api == null
        ? Future.value(false)
        : csPluginHasSettings(api);
  }

  @override
  void dispose() {
    final hasPendingText = _textDebounce.values.any((timer) => timer.isActive);
    for (final timer in _textDebounce.values) {
      timer.cancel();
    }
    // Leaving immediately after typing must not discard the last edit.
    if (hasPendingText) unawaited(_persist());
    super.dispose();
  }

  Future<List<ProviderSettingSchema>?> _loadSchema() async {
    // CloudStream (`cs:`) sources live natively, not in the JS runtime, so
    // there is no JS schema to wait for — return early and let the native
    // settings card (or the no-settings state) below handle them.
    if (_csApiName != null) return null;
    // TV skips loadAll at boot; open settings before playback and the JS
    // provider may not be in the runtime yet.
    if (_manager.get(widget.sourceId) == null) {
      final loaded = await sl<ProviderRegistry>().ensureRuntimeLoaded(
        widget.sourceId,
      );
      if (!loaded) {
        throw StateError(
          'Could not load ${widget.displayName ?? widget.sourceId}. '
          'Try again or check that the source is enabled.',
        );
      }
    }
    final provider = _manager.get(widget.sourceId);
    if (provider == null) return null;
    final raw = await provider.getSettingsSchema();
    if (raw == null) return null;
    final parsed = ProviderSettingSchema.parseAll(raw);
    // Seed: saved row blended on top of schema defaults so newly-added
    // fields show their default.
    final saved = _repo.getFor(_key);
    final values = <String, dynamic>{};
    for (final entry in parsed) {
      if (saved.containsKey(entry.key)) {
        values[entry.key] = _coerceSavedValue(entry, saved[entry.key]);
      } else {
        values[entry.key] = entry.defaultValue;
      }
    }
    if (mounted) {
      setState(() => _values = values);
    } else {
      _values = values;
    }
    return parsed;
  }

  /// Re-shape a saved Hive value to the type the schema expects so a
  /// renamed/retyped field can't crash the form.
  Object? _coerceSavedValue(ProviderSettingSchema schema, Object? raw) {
    switch (schema.type) {
      case ProviderSettingType.bool_:
        return raw is bool ? raw : schema.defaultValue;
      case ProviderSettingType.enum_:
        if (raw is String && schema.options.any((o) => o.value == raw)) {
          return raw;
        }
        return schema.defaultValue;
      case ProviderSettingType.multiEnum:
        if (raw is List) {
          final allowed = schema.options.map((o) => o.value).toSet();
          return raw.whereType<String>().where(allowed.contains).toList();
        }
        return schema.defaultValue;
      case ProviderSettingType.text:
        return raw is String ? raw : schema.defaultValue;
    }
  }

  /// Persist the full map and mirror it into the JS runtime so the next
  /// provider call reads the updated values.
  Future<void> _persist() async {
    // Capture this edit before awaiting Hive: a later edit/reset must not make
    // an older write apply a different map to the runtime.
    final values = Map<String, dynamic>.from(_values);
    final manager = _manager;
    final sourceId = widget.sourceId;
    await _repo.setFor(_key, values);
    manager.setSettings(sourceId, values);
  }

  void _updateImmediate(String key, Object? value) {
    setState(() => _values[key] = value);
    // ignore: discarded_futures
    _persist();
  }

  void _updateDebounced(String key, String value) {
    _values[key] = value;
    _textDebounce[key]?.cancel();
    _textDebounce[key] = Timer(const Duration(milliseconds: 300), () {
      // ignore: discarded_futures
      _persist();
    });
  }

  Future<void> _resetDefaults(List<ProviderSettingSchema> schema) async {
    final defaults = <String, dynamic>{
      for (final s in schema) s.key: s.defaultValue,
    };
    for (final timer in _textDebounce.values) {
      timer.cancel();
    }
    _textDebounce.clear();
    await _repo.clearFor(_key);
    if (!mounted) return;
    setState(() {
      _values = defaults;
      _textResetRevision++;
    });
    _manager.setSettings(widget.sourceId, defaults);
  }

  Future<void> _pickEnum(ProviderSettingSchema schema) async {
    // Windows always uses the desktop choice dialog (desktop panels are on).
    final selected = await showGraphiteSettingsChoice<String>(
      context,
      title: schema.label,
      options: [
        for (final option in schema.options) (option.value, option.label),
      ],
      current: _values[schema.key] as String? ?? '',
    );
    if (mounted && selected != null) _updateImmediate(schema.key, selected);
  }

  List<Widget> _buildSchemaList(List<ProviderSettingSchema> schema) {
    return [
      GraphiteSettingsPanel(
        margin: EdgeInsets.zero,
        children: [for (final entry in schema) _buildDesktopEntry(entry)],
      ),
      const SizedBox(height: 16),
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          onPressed: () => _resetDefaults(schema),
          icon: const Icon(Icons.restore_outlined, size: 20),
          label: Text(context.l10n.resetToDefaults),
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    // Windows: the scope gives the app bar its desktop header (src-3 A).
    return DesktopProviderScope(child: _scaffold(context));
  }

  Widget _scaffold(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: settingsAppBar(widget.displayName ?? widget.sourceId),
      body: FutureBuilder<List<ProviderSettingSchema>?>(
        future: _schemaFuture,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return Center(
              child: CircularProgressIndicator(color: AppColors.accent),
            );
          }
          if (snapshot.hasError) {
            return EmptyState(
              icon: Icons.error_outline_rounded,
              message: 'Could not load settings:\n${snapshot.error}',
            );
          }
          final data = snapshot.data;
          final schema = (data != null && data.isNotEmpty) ? data : null;
          return FutureBuilder<bool>(
            future: _nativeSettingsFuture,
            builder: (context, nativeSnap) {
              final hasNative = nativeSnap.data ?? false;
              if (schema == null && !hasNative) {
                return EmptyState(
                  icon: Icons.tune,
                  message: context.l10n.thisSourceHasNoSettings,
                );
              }
              return ListView(
                clipBehavior: Clip.hardEdge,
                // Desktop padding (22) is the only layout on Windows.
                padding: const EdgeInsets.fromLTRB(22, 8, 22, 24),
                children: [
                  if (hasNative) _providerSettingsCard(),
                  if (hasNative && schema != null) const SizedBox(height: 8),
                  if (schema != null) ..._buildSchemaList(schema),
                ],
              );
            },
          );
        },
      ),
    );
  }

  /// Tile that opens the CloudStream plugin's OWN settings UI (native sheet).
  Widget _providerSettingsCard() {
    return _card(
      child: ListTile(
        leading: Icon(Icons.tune_rounded, color: AppColors.accent),
        title: Text(context.l10n.providerSettings, style: AppText.body),
        subtitle: Text(
          context.l10n.openThisSourceSOwnSettingsEGServerLanguage,
          style: AppText.caption,
        ),
        trailing: const Icon(
          Icons.open_in_new_rounded,
          size: 18,
          color: AppColors.textSecondary,
        ),
        onTap: () {
          final api = _csApiName;
          if (api != null) csPluginOpenSettings(api);
        },
      ),
    );
  }

  Widget _card({required Widget child, EdgeInsets? padding}) => Container(
    margin: const EdgeInsets.symmetric(vertical: 4),
    padding: padding,
    decoration: BoxDecoration(
      color: AppColors.surface,
      borderRadius: BorderRadius.circular(12),
    ),
    child: child,
  );

  /// Desktop schema controls keep the shared persistence and runtime owners;
  /// presentation never rewrites the provider's schema or setting keys.
  Widget _buildDesktopEntry(ProviderSettingSchema schema) {
    switch (schema.type) {
      case ProviderSettingType.bool_:
        final value = _values[schema.key] as bool? ?? false;
        return GraphiteSettingsControl(
          icon: Icons.toggle_on_outlined,
          title: schema.label,
          onTap: () => _updateImmediate(schema.key, !value),
          trailing: Switch(
            value: value,
            onChanged: (next) => _updateImmediate(schema.key, next),
          ),
        );
      case ProviderSettingType.enum_:
        final value = _values[schema.key] as String?;
        final label =
            schema.options
                .where((option) => option.value == value)
                .map((option) => option.label)
                .firstOrNull ??
            value ??
            '';
        return GraphiteSettingsControl(
          icon: Icons.list_alt_outlined,
          title: schema.label,
          subtitle: label,
          onTap: () => _pickEnum(schema),
        );
      case ProviderSettingType.multiEnum:
        final raw = _values[schema.key];
        final selected = raw is List
            ? raw.whereType<String>().toSet()
            : <String>{};
        return Padding(
          padding: const EdgeInsets.all(22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                schema.label,
                style: AppText.body.copyWith(color: AppColors.textPrimary),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final option in schema.options)
                    FilterChip(
                      label: Text(option.label),
                      selected: selected.contains(option.value),
                      onSelected: (next) {
                        final updated = selected.toSet();
                        next
                            ? updated.add(option.value)
                            : updated.remove(option.value);
                        _updateImmediate(schema.key, updated.toList());
                      },
                    ),
                ],
              ),
            ],
          ),
        );
      case ProviderSettingType.text:
        return Padding(
          padding: const EdgeInsets.all(22),
          child: TextFormField(
            key: ValueKey('${schema.key}:$_textResetRevision'),
            initialValue: _values[schema.key] as String? ?? '',
            style: AppText.body.copyWith(color: AppColors.textPrimary),
            decoration: InputDecoration(
              labelText: schema.label,
              filled: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            onChanged: (next) => _updateDebounced(schema.key, next),
          ),
        );
    }
  }
}
