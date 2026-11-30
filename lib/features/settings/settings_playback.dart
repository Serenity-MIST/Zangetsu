// Playback settings: quality, autoplay, speed, subtitles.
part of 'settings_screen.dart';

// ---------------------------------------------------------------------------
// Playback
// ---------------------------------------------------------------------------

/// App-wide playback defaults — default quality / audio, autoplay, speed,
/// skip interval, keep-screen-on and resume. Reads and writes the shared
/// [PlaybackPrefs] singleton; rebuilds after each change so the value
/// subtitles stay current.
class PlaybackSettingsScreen extends StatefulWidget {
  const PlaybackSettingsScreen({super.key});

  @override
  State<PlaybackSettingsScreen> createState() => _PlaybackSettingsScreenState();
}

class _PlaybackSettingsScreenState extends State<PlaybackSettingsScreen> {
  PlaybackPrefs get _prefs => sl<PlaybackPrefs>();

  bool _shadersReady = ShaderPresets.downloaded;
  bool _shaderDownloading = false;
  double _shaderProgress = 0;

  // The main picker: Off + the three filters. The GPU tier (Mid/High) is a
  // separate row below.

  @override
  void initState() {
    super.initState();
    // No cache size here: the page links to Storage instead (set-6).
    ShaderPresets.refreshDownloaded().then((v) {
      if (mounted) setState(() => _shadersReady = v);
    });
  }

  // ── Video enhancement (GLSL upscaling shaders, downloaded on demand) ────────
  Future<void> _downloadShaders() async {
    if (_shaderDownloading) return;
    setState(() {
      _shaderDownloading = true;
      _shaderProgress = 0;
    });
    final ok = await ShaderPresets.download(
      onProgress: (p) {
        if (mounted) setState(() => _shaderProgress = p);
      },
    );
    if (!mounted) return;
    setState(() {
      _shaderDownloading = false;
      _shadersReady = ok;
    });
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.l10n.shaderDownloadFailedCheckNetwork)),
      );
    } else {
      // Default to Sharpen so the download has an immediate, visible effect.
      if (_prefs.videoShaderStyle == 'off') {
        await _prefs.setVideoShaderStyle('a');
      }
      if (mounted) setState(() {});
    }
  }

  Future<void> _pickShaderStyle() async {
    final l10n = context.l10n;
    final picked = await _pick<String>(
      title: l10n.anime4kEnhancement,
      options: shaderStylePickerOptions(l10n),
      current: _prefs.videoShaderStyle,
    );
    if (picked == null) return;
    await _prefs.setVideoShaderStyle(picked);
    if (mounted) setState(() {});
  }

  Future<void> _pickShaderTier() async {
    final l10n = context.l10n;
    final picked = await _pick<String>(
      title: l10n.anime4kGPUTier,
      options: shaderTierPickerOptions(l10n),
      current: _prefs.videoShaderTier,
    );
    if (picked == null) return;
    await _prefs.setVideoShaderTier(picked);
    if (mounted) setState(() {});
  }

  /// Windows mpv buffer size presets (value, label).
  static List<(String, String)> _bufferSizeOptions(AppLocalizations l10n) => [
    ('low', l10n.bufferSizeLow),
    ('default', l10n.bufferSizeDefault),
    ('high', l10n.bufferSizeHigh),
  ];

  /// Windows mpv buffer length presets (value, label).
  static List<(String, String)> _bufferLengthOptions(AppLocalizations l10n) => [
    ('low', l10n.bufferLengthLow),
    ('default', l10n.bufferLengthDefault),
    ('high', l10n.bufferLengthHigh),
    ('max', l10n.bufferLengthMax),
  ];

  /// Picks the Windows video buffer size preset.
  Future<void> _pickBufferSize() async {
    final l10n = context.l10n;
    final picked = await _pick<String>(
      title: l10n.videoBufferSize,
      options: _bufferSizeOptions(l10n),
      current: _prefs.videoBufferSize,
    );
    if (picked == null) return;
    await _prefs.setVideoBufferSize(picked);
    if (mounted) setState(() {});
  }

  /// Picks the Windows video buffer length preset.
  Future<void> _pickBufferLength() async {
    final l10n = context.l10n;
    final picked = await _pick<String>(
      title: l10n.videoBufferLength,
      options: _bufferLengthOptions(l10n),
      current: _prefs.videoBufferLength,
    );
    if (picked == null) return;
    await _prefs.setVideoBufferLength(picked);
    if (mounted) setState(() {});
  }

  /// Multi-select of which fields the in-player info overlay shows.
  Future<void> _pickPlayerInfo() async {
    final selected = _prefs.playerInfoFields.toSet();
    await showGraphiteSettingsMultiChoice<String>(
      context,
      title: context.l10n.playerInfoOverlay,
      description: context.l10n.pickWhatShowsOverVideo,
      options: kPlayerInfoFields,
      selected: selected,
    );
    // Persist the ticked fields in canonical (display) order.
    final ordered = [
      for (final f in kPlayerInfoFields)
        if (selected.contains(f.$1)) f.$1,
    ];
    await _prefs.setPlayerInfoFields(ordered);
    if (mounted) setState(() {});
  }

  // Ordered (value, label) options for each picker.
  static const List<(String, String)> _qualityOptions = [
    ('auto', 'Auto'),
    ('highest', 'Highest'),
    ('1080p', '1080p'),
    ('720p', '720p'),
    ('480p', '480p'),
  ];

  static const List<(String, String)> _audioOptions = [
    ('sub', 'Sub'),
    ('dub', 'Dub'),
  ];

  static const List<(double, String)> _speedOptions = [
    (0.5, '0.5x'),
    (0.75, '0.75x'),
    (1.0, '1x'),
    (1.25, '1.25x'),
    (1.5, '1.5x'),
    (2.0, '2x'),
    (2.5, '2.5x'),
    (3.0, '3x'),
    (4.0, '4x'),
    (5.0, '5x'),
  ];

  static const List<(int, String)> _skipOptions = [
    (5, '5s'),
    (10, '10s'),
    (15, '15s'),
    (30, '30s'),
  ];

  String _labelFor<T>(List<(T, String)> options, T value, String fallback) {
    for (final (v, label) in options) {
      if (v == value) return label;
    }
    return fallback;
  }

  /// Option picker: the graphite settings choice dialog. This page only
  /// opens inside the Windows settings workspace.
  Future<T?> _pick<T>({
    required String title,
    required List<(T, String)> options,
    required T current,
  }) {
    return showGraphiteSettingsChoice<T>(
      context,
      title: title,
      options: options,
      current: current,
    );
  }

  Future<void> _pickQuality() async {
    final picked = await _pick<String>(
      title: context.l10n.defaultQuality,
      options: _qualityOptions,
      current: _prefs.defaultQuality,
    );
    if (picked == null) return;
    await _prefs.setDefaultQuality(picked);
    if (mounted) setState(() {});
  }

  /// Decoder choices: Windows names the D3D11 path mpv actually uses.
  List<(String, String)> _decoderOptions(AppLocalizations l10n) =>
      kWindowsDecoderOptions;

  Future<void> _pickDecoder() async {
    final l10n = context.l10n;
    final picked = await _pick<String>(
      title: l10n.videoDecoder,
      options: _decoderOptions(l10n),
      current: _prefs.videoDecoder,
    );
    if (picked == null) return;
    await _prefs.setVideoDecoder(picked);
    if (mounted) setState(() {});
  }

  Future<void> _pickAudio() async {
    final picked = await _pick<String>(
      title: context.l10n.defaultAudio,
      options: _audioOptions,
      current: _prefs.defaultCategory,
    );
    if (picked == null) return;
    await _prefs.setDefaultCategory(picked);
    if (mounted) setState(() {});
  }

  Future<void> _pickSpeed() async {
    final picked = await _pick<double>(
      title: context.l10n.defaultSpeed,
      options: _speedOptions,
      current: _prefs.defaultSpeed,
    );
    if (picked == null) return;
    await _prefs.setDefaultSpeed(picked);
    if (mounted) setState(() {});
  }

  Future<void> _pickCloseConfirmation() async {
    final l10n = context.l10n;
    final picked = await showGraphiteSettingsChoice<String>(
      context,
      title: l10n.closeConfirmation,
      description:
          'From the full window, the first Esc or Back goes to the watch '
          'page. This choice decides what closes the player from there.',
      options: kWindowsCloseConfirmOptions,
      current: _prefs.closeConfirmation,
    );
    if (picked == null) return;
    await _prefs.setCloseConfirmation(picked);
    if (mounted) setState(() {});
  }

  /// Chooses what happens when every online source fails or stalls and a
  /// finished download of the same episode exists.
  Future<void> _pickLocalDownloadFallback() async {
    final picked = await _pick<String>(
      title: context.l10n.playDownloadedCopyIfFails,
      options: [
        ('auto', context.l10n.switchAutomatically),
        ('ask', context.l10n.askFirst),
        ('off', context.l10n.off),
      ],
      current: _prefs.localDownloadFallback,
    );
    if (picked == null) return;
    await _prefs.setLocalDownloadFallback(picked);
    if (mounted) setState(() {});
  }

  Future<void> _pickSeekSeconds() async {
    final picked = await _pick<int>(
      title: context.l10n.seekButtonDuration,
      options: _skipOptions,
      current: _prefs.tvSeekSeconds,
    );
    if (picked == null) return;
    await _prefs.setTvSeekSeconds(picked);
    if (mounted) setState(() {});
  }

  /// A boolean row rendered as a [SwitchListTile.adaptive] styled to sit
  /// inside a [SettingsCard] alongside the [SettingsTile] picker rows.
  Widget _toggleRow({
    required IconData icon,
    required String title,
    required bool value,
    required ValueChanged<bool> onChanged,
    String? subtitle,
  }) {
    // A SettingsTile with a trailing Switch — identical geometry (icon inset,
    // size, gap, right padding) to every other row, so icons and labels line up
    // in one clean column. subtitleMaxLines:null lets long descriptions wrap.
    return SettingsTile(
      icon: icon,
      title: title,
      subtitle: subtitle,
      subtitleMaxLines: null,
      onTap: () => onChanged(!value),
      trailing: Switch.adaptive(
        value: value,
        onChanged: onChanged,
        activeThumbColor: AppColors.accent,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    );
  }

  // R5 row titles. Hard-coded English (Windows-only rows); the search index
  // uses the same strings so a search hit finds the row by its title.
  static const listIdleToggleTitle = 'Auto-pause idle titles';
  static const listIdlePauseTitle = 'Move to Paused after';
  static const listIdleDropTitle = 'Move to Dropped after';

  /// R5 (Windows): the auto Paused/Dropped toggle plus its two day sliders
  /// (shown only while the toggle is on).
  List<Widget> _listIdleRows() {
    final idle = ListIdleRunner.instance;
    return [
      _toggleRow(
        icon: Icons.snooze_rounded,
        title: listIdleToggleTitle,
        subtitle:
            'Watching or Reading titles with no progress move to Paused, '
            'then to Dropped. Trackers are updated too, with Undo.',
        value: idle.enabled,
        onChanged: (v) async {
          await idle.setEnabled(v);
          if (mounted) setState(() {});
        },
      ),
      if (idle.enabled) ...[
        _listIdleDaysRow(
          key: 'list-idle-pause-days',
          title: listIdlePauseTitle,
          value: idle.pauseDays,
          suffix: 'days without progress',
          onSave: idle.setPauseDays,
          defaultDays: ListIdleRule.defaultPauseDays,
        ),
        _listIdleDaysRow(
          key: 'list-idle-drop-days',
          title: listIdleDropTitle,
          value: idle.dropDays,
          suffix: 'more days in Paused',
          onSave: idle.setDropDays,
          defaultDays: ListIdleRule.defaultDropDays,
        ),
      ],
    ];
  }

  /// One 7–30 day slider row. Holds the value locally while dragging and
  /// saves on release (no Hive write per tick), like the MegaSkip slider.
  Widget _listIdleDaysRow({
    required String key,
    required String title,
    required int value,
    required String suffix,
    required Future<void> Function(int) onSave,
    required int defaultDays,
  }) {
    // Windows settings: the shared slider row (value, unit and default in
    // the subtitle). It holds the value while dragging and saves on release.
    return DesktopSettingsSlider(
      key: ValueKey(key),
      sliderKey: ValueKey('$key-slider'),
      icon: Icons.schedule_rounded,
      title: title,
      value: value.toDouble(),
      min: ListIdleRule.minDays.toDouble(),
      max: ListIdleRule.maxDays.toDouble(),
      divisions: ListIdleRule.maxDays - ListIdleRule.minDays,
      format: (v) => '${v.round()}',
      unit: (_) => suffix,
      defaultValue: defaultDays.toDouble(),
      onChangeEnd: (v) async {
        await onSave(v.round());
        if (mounted) setState(() {});
      },
    );
  }

  /// MegaSkip jump-size slider (5–180s), shown under the MegaSkip toggle.
  /// The shared desktop slider row (drag, click or arrow keys), with the jump
  /// in seconds and the default in the subtitle. It persists on release.
  Widget _megaSkipDurationRow() {
    return DesktopSettingsSlider(
      key: const ValueKey('megaskip-duration-desktop'),
      sliderKey: const ValueKey('megaskip-duration-slider'),
      icon: Icons.timer_outlined,
      title: context.l10n.megaSkipDuration,
      value: _prefs.megaSkipSeconds.toDouble(),
      min: PlaybackPrefs.megaSkipMin.toDouble(),
      max: PlaybackPrefs.megaSkipMax.toDouble(),
      divisions: PlaybackPrefs.megaSkipMax - PlaybackPrefs.megaSkipMin,
      format: (v) => '${v.round()}',
      unit: (v) => context.l10n.desktopSecondsUnit(v.round()),
      // 85 s is PlaybackPrefs.megaSkipSeconds' stored default.
      defaultValue: 85,
      onChangeEnd: (v) async {
        await _prefs.setMegaSkipSeconds(v.round());
        if (mounted) setState(() {});
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: settingsPageBackground(context),
      appBar: settingsAppBar(context.l10n.playback),
      body: SettingsSearchList(
        // No focus ring paints outside the rows, so keep the normal clip and
        // rows don't bleed past the list edge while scrolling.
        clipBehavior: Clip.hardEdge,
        padding: const EdgeInsets.only(top: 4, bottom: 28),
        children: [
          // ── Quality & audio ─────────────────────────────────────────────
          SettingsSectionLabel(context.l10n.qualityAndAudio),
          SettingsCard(
            children: [
              SettingsTile(
                autofocus: true,
                icon: Icons.high_quality_outlined,
                title: context.l10n.defaultQuality,
                subtitle: _labelFor(
                  _qualityOptions,
                  _prefs.defaultQuality,
                  _prefs.defaultQuality,
                ),
                onTap: _pickQuality,
              ),
              SettingsTile(
                icon: Icons.translate_rounded,
                title: context.l10n.defaultAudioAnimeSubDub,
                subtitle: _labelFor(
                  _audioOptions,
                  _prefs.defaultCategory,
                  _prefs.defaultCategory,
                ),
                onTap: _pickAudio,
              ),
              SettingsTile(
                icon: Icons.speed_outlined,
                title: context.l10n.defaultSpeed,
                subtitle: _labelFor(
                  _speedOptions,
                  _prefs.defaultSpeed,
                  '${_prefs.defaultSpeed}x',
                ),
                onTap: _pickSpeed,
              ),
              SettingsTile(
                icon: Icons.memory_outlined,
                title: context.l10n.videoDecoder,
                subtitle: _labelFor(
                  _decoderOptions(context.l10n),
                  _prefs.videoDecoder,
                  kWindowsDecoderOptions.first.$2,
                ),
                onTap: _pickDecoder,
              ),
              // No video renderer row: Windows fixes output to its embedded
              // surface so renderer changes cannot create an uncontrolled
              // external mpv window.
              // Anime4K GLSL upscaling — downloaded on demand. One row = Off /
              // Mid / High (GPU tier). Anime-tuned; may over-sharpen live action.
              SettingsTile(
                icon: Icons.auto_awesome_outlined,
                title: context.l10n.anime4kEnhancement,
                subtitle: _shaderDownloading
                    ? context.l10n.downloadingPercent(
                        (_shaderProgress * 100).round(),
                      )
                    : (!_shadersReady
                          ? context.l10n.tapToDownloadShaders
                          : shaderStylePickerLabel(
                              context.l10n,
                              _prefs.videoShaderStyle,
                            )),
                trailing: _shaderDownloading
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : null,
                onTap: _shaderDownloading
                    ? null
                    : (!_shadersReady ? _downloadShaders : _pickShaderStyle),
              ),
              if (_shadersReady && _prefs.videoShaderStyle != 'off')
                SettingsTile(
                  icon: Icons.speed_outlined,
                  title: context.l10n.anime4kGPUTier,
                  subtitle: shaderTierPickerLabel(
                    context.l10n,
                    _prefs.videoShaderTier,
                  ),
                  onTap: _pickShaderTier,
                ),
            ],
          ),

          // ── Player ──────────────────────────────────────────────────────
          // Windows embeds its own player, but its bar arrangement remains
          // editable.
          SettingsSectionLabel(context.l10n.sectionPlayer),
          SettingsCard(
            children: [
              SettingsTile(
                icon: Icons.tune_rounded,
                title: context.l10n.playerControls,
                subtitle: context.l10n.reorderOrHideTheButtonsOnThePlayerBar,
                onTap: () async {
                  await Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const PlayerControlsScreen(),
                    ),
                  );
                  if (mounted) setState(() {});
                },
              ),
            ],
          ),

          // ── Playback behaviour ──────────────────────────────────────────
          SettingsSectionLabel(context.l10n.playback),
          SettingsCard(
            children: [
              _toggleRow(
                icon: Icons.history_outlined,
                title: context.l10n.resumePlayback,
                subtitle: context.l10n.continueFromWhereYouLeftOff,
                value: _prefs.autoResume,
                onChanged: (v) async {
                  await _prefs.setAutoResume(v);
                  if (mounted) setState(() {});
                },
              ),
              _toggleRow(
                icon: Icons.visibility_outlined,
                title: context.l10n.askBeforeJumping,
                subtitle: context.l10n.askBeforeJumpingSubtitle,
                value: _prefs.askOnJump,
                onChanged: (v) async {
                  await _prefs.setAskOnJump(v);
                  if (mounted) setState(() {});
                },
              ),
              _toggleRow(
                icon: Icons.playlist_add_check_rounded,
                title: context.l10n.autoAddToMyList,
                subtitle: context.l10n.addATitleToMyListWhenYouStartWatchingIt,
                value: _prefs.autoAddToMyList,
                onChanged: (v) async {
                  await _prefs.setAutoAddToMyList(v);
                  if (mounted) setState(() {});
                },
              ),
              _toggleRow(
                icon: Icons.sync_rounded,
                title: context.l10n.autoTrack,
                subtitle: context.l10n.autoTrackSubtitle,
                value: _prefs.autoTrack,
                onChanged: (v) async {
                  await _prefs.setAutoTrack(v);
                  if (mounted) setState(() {});
                },
              ),
              // R5: auto Paused/Dropped for idle titles.
              ..._listIdleRows(),
              SettingsTile(
                icon: Icons.exit_to_app_outlined,
                title: context.l10n.closeConfirmation,
                subtitle: windowsCloseConfirmLabel(_prefs.closeConfirmation),
                onTap: _pickCloseConfirmation,
              ),
              // Play a finished download when every online source fails.
              SettingsTile(
                icon: Icons.download_done_rounded,
                title: context.l10n.playDownloadedCopyIfFails,
                subtitle: switch (_prefs.localDownloadFallback) {
                  'ask' => context.l10n.askFirst,
                  'off' => context.l10n.off,
                  _ => context.l10n.switchAutomatically,
                },
                onTap: _pickLocalDownloadFallback,
              ),
              _toggleRow(
                icon: Icons.skip_next_outlined,
                title: context.l10n.autoplayNextEpisode,
                value: _prefs.autoplayNext,
                onChanged: (v) async {
                  await _prefs.setAutoplayNext(v);
                  if (mounted) setState(() {});
                },
              ),
              _toggleRow(
                icon: Icons.fast_forward_outlined,
                title: context.l10n.autoSkipFillerEpisodes,
                subtitle: context.l10n.autoSkipFillerSubtitle,
                value: _prefs.autoSkipFiller,
                onChanged: (v) async {
                  await _prefs.setAutoSkipFiller(v);
                  if (mounted) setState(() {});
                },
              ),
              _toggleRow(
                icon: Icons.movie_outlined,
                title: context.l10n.autoplayTrailer,
                subtitle: context.l10n.playATitleSTrailerOnItsDetailPage,
                value: _prefs.autoplayTrailer,
                onChanged: (v) async {
                  await _prefs.setAutoplayTrailer(v);
                  if (mounted) setState(() {});
                },
              ),
              _toggleRow(
                icon: Icons.high_quality_outlined,
                title: context.l10n.playTrailersInHD,
                subtitle: context.l10n.playTrailersInHDSubtitle,
                value: _prefs.trailerHd,
                onChanged: (v) async {
                  await _prefs.setTrailerHd(v);
                  if (mounted) setState(() {});
                },
              ),
              _toggleRow(
                icon: Icons.fast_forward_outlined,
                title: context.l10n.skipIntroButton,
                subtitle: context.l10n.showSkipOpeningEndingOnAnimeWhenDetected,
                value: _prefs.skipIntro,
                onChanged: (v) async {
                  await _prefs.setSkipIntro(v);
                  if (mounted) setState(() {});
                },
              ),
              // No content warnings row: Windows has no warning card.
              _toggleRow(
                icon: Icons.fast_forward_rounded,
                title: context.l10n.autoSkipOpening,
                subtitle: context.l10n.jumpPastTheOPOnItsOwnNoTap,
                value: _prefs.autoSkipOp,
                onChanged: (v) async {
                  await _prefs.setAutoSkipOp(v);
                  if (mounted) setState(() {});
                },
              ),
              _toggleRow(
                icon: Icons.fast_forward_rounded,
                title: context.l10n.autoSkipRecap,
                subtitle: context.l10n.jumpPastThePreviouslyOnRecapNoTap,
                value: _prefs.autoSkipRecap,
                onChanged: (v) async {
                  await _prefs.setAutoSkipRecap(v);
                  if (mounted) setState(() {});
                },
              ),
              _toggleRow(
                icon: Icons.fast_forward_rounded,
                title: context.l10n.autoSkipEnding,
                subtitle: context.l10n.jumpPastTheEDOnItsOwnNoTap,
                value: _prefs.autoSkipEd,
                onChanged: (v) async {
                  await _prefs.setAutoSkipEd(v);
                  if (mounted) setState(() {});
                },
              ),
              _toggleRow(
                icon: Icons.keyboard_double_arrow_right_rounded,
                title: context.l10n.megaskipButton,
                subtitle: context.l10n.aJumpForwardButtonInThePlayerAnyVideo,
                value: _prefs.megaSkip,
                onChanged: (v) async {
                  await _prefs.setMegaSkip(v);
                  if (mounted) setState(() {});
                },
              ),
              if (_prefs.megaSkip) _megaSkipDurationRow(),
              // Desktop shortcuts use this duration even without seek buttons.
              SettingsTile(
                icon: Icons.timer_outlined,
                title: context.l10n.seekButtonDuration,
                // Name the keys/buttons this step drives (DesktopPlayerInput).
                subtitle:
                    '${context.l10n.secondsShort(_prefs.tvSeekSeconds)}'
                    ' · arrow keys, J / L and the mouse Forward button',
                onTap: _pickSeekSeconds,
              ),
              _toggleRow(
                icon: Icons.screen_lock_portrait_outlined,
                title: context.l10n.keepScreenOn,
                value: _prefs.keepScreenOn,
                onChanged: (v) async {
                  await _prefs.setKeepScreenOn(v);
                  if (mounted) setState(() {});
                },
              ),
              // No orientation or portrait watch-page rows: the Windows player
              // always opens on the desktop watch page, and theatre / full
              // screen are picked from that page.
              SettingsTile(
                icon: Icons.info_outline_rounded,
                title: context.l10n.playerInfoOverlay,
                subtitle: _prefs.playerInfoFields.isEmpty
                    ? context.l10n.playerInfoOff
                    : context.l10n.playerInfoFieldsCount(
                        _prefs.playerInfoFields.length,
                      ),
                onTap: _pickPlayerInfo,
              ),
              _toggleRow(
                icon: Icons.high_quality_outlined,
                title: context.l10n.showQualityLabel,
                subtitle: context.l10n.plainQualityTextEG1080pOnTheTopBarRight,
                value: _prefs.alwaysShowQuality,
                onChanged: (v) async {
                  await _prefs.setAlwaysShowQuality(v);
                  if (mounted) setState(() {});
                },
              ),
            ],
          ),

          // No gestures section: touch gestures have no desktop effect;
          // Windows uses keyboard and mouse.

          // ── Cache (buffering + clear) ───────────────────────────────────
          SettingsSectionLabel(context.l10n.sectionCache),
          SettingsCard(
            children: [
              // The mpv buffer preset pickers.
              SettingsTile(
                icon: Icons.memory_rounded,
                title: context.l10n.videoBufferSize,
                subtitle: _labelFor(
                  _bufferSizeOptions(context.l10n),
                  _prefs.videoBufferSize,
                  context.l10n.bufferSizeDefault,
                ),
                onTap: _pickBufferSize,
              ),
              SettingsTile(
                icon: Icons.timelapse_rounded,
                title: context.l10n.videoBufferLength,
                subtitle: _labelFor(
                  _bufferLengthOptions(context.l10n),
                  _prefs.videoBufferLength,
                  context.l10n.bufferLengthDefault,
                ),
                onTap: _pickBufferLength,
              ),
              // set-6: caches are sized and cleared in one place, Storage, so
              // this row links there instead of duplicating it.
              SettingsTile(
                key: const ValueKey('playback-storage-link'),
                icon: Icons.storage_rounded,
                title: context.l10n.cacheAndStorage,
                subtitle: context.l10n.cacheAndStorageSubtitle,
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const StorageSettingsScreen(),
                  ),
                ),
              ),
            ],
          ),

          // ── Subtitles ───────────────────────────────────────────────────
          SettingsSectionLabel(context.l10n.subtitles),
          SettingsCard(
            children: [
              // libass is the mpv renderer's .ass styling.
              _toggleRow(
                icon: Icons.subtitles_outlined,
                title: context.l10n.styledSubtitlesLibass,
                subtitle: context.l10n.styledSubtitlesLibassSubtitlePlayback,
                value: _prefs.styledSubtitles,
                onChanged: (v) async {
                  await _prefs.setStyledSubtitles(v);
                  if (mounted) setState(() {});
                },
              ),
              SettingsTile(
                icon: Icons.text_fields_rounded,
                title: context.l10n.subtitleStyle,
                subtitle: context.l10n.subtitleStyleSubtitle,
                onTap: () => openSubtitleStyleSheet(context, null, () {
                  if (mounted) setState(() {});
                }),
              ),
              SettingsTile(
                icon: Icons.vpn_key_outlined,
                title: context.l10n.opensubtitlesAPIKey,
                subtitle: _prefs.subtitleApiKey.trim().isEmpty
                    ? context.l10n.requiredForOnlineSubtitleSearch
                    : context.l10n.keySavedOnlineSearchEnabled,
                onTap: _editSubtitleApiKey,
              ),
              SettingsTile(
                icon: Icons.language_outlined,
                title: context.l10n.subtitleLanguage,
                subtitle: () {
                  final p = _prefs.subtitlePreference;
                  if (p.isEmpty) return context.l10n.auto;
                  if (p == 'off') return context.l10n.off;
                  return languageByPref(p)?.name ?? p.toUpperCase();
                }(),
                onTap: _pickSubtitleLanguage,
              ),
              _toggleRow(
                icon: Icons.download_outlined,
                title: context.l10n.autoDownloadSubtitles,
                subtitle: context.l10n.whenTheSourceHasNoSubtitleInYourLanguage,
                value: _prefs.autoDownloadSubtitles,
                onChanged: (v) async {
                  await _prefs.setAutoDownloadSubtitles(v);
                  if (mounted) setState(() {});
                },
              ),
              _toggleRow(
                icon: Icons.translate_outlined,
                title: context.l10n.autoTranslateSubtitles,
                subtitle: context
                    .l10n
                    .translateToYourLanguageOnPlayWhenTheSourceHasNone,
                value: _prefs.autoTranslateSubtitles,
                onChanged: (v) async {
                  await _prefs.setAutoTranslateSubtitles(v);
                  if (mounted) setState(() {});
                },
              ),
              if (_prefs.autoTranslateSubtitles)
                SettingsTile(
                  icon: Icons.g_translate_outlined,
                  title: context.l10n.translateSubtitlesTo,
                  subtitle: _prefs.translateSubtitleTo.isEmpty
                      ? context.l10n.pickALanguage
                      : (languageByPref(_prefs.translateSubtitleTo)?.name ??
                            _prefs.translateSubtitleTo.toUpperCase()),
                  onTap: _pickTranslateLanguage,
                ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _pickTranslateLanguage() async {
    final picked = await _pick<String>(
      title: context.l10n.translateSubtitlesTo,
      options: [for (final l in kSubtitleLanguages) (l.iso1, l.name)],
      current: _prefs.translateSubtitleTo,
    );
    if (picked == null) return;
    await _prefs.setTranslateSubtitleTo(picked);
    if (mounted) setState(() {});
  }

  Future<void> _pickSubtitleLanguage() async {
    final picked = await showSubtitleLanguagePicker(
      context,
      _prefs.subtitlePreference,
    );
    if (picked == null) return; // dismissed
    await _prefs.setSubtitlePreference(picked);
    if (mounted) setState(() {});
  }

  /// Prompts for the OpenSubtitles API key and saves it to [PlaybackPrefs].
  /// A free key is created at opensubtitles.com → Consumers.
  Future<void> _editSubtitleApiKey() async {
    final key = await showDialog<String>(
      context: context,
      builder: (_) => _ApiKeyDialog(initial: _prefs.subtitleApiKey),
    );
    if (key == null) return; // dismissed
    await _prefs.setSubtitleApiKey(key.trim());
    if (mounted) setState(() {});
  }
}
