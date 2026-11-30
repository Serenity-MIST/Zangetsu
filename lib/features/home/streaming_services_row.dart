import 'package:flutter/material.dart';

import '../../core/di/injector.dart';
import '../../core/metadata/streaming_providers.dart';
import '../../core/metadata/streaming_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_text.dart';
import '../../core/ui/row_skeleton.dart';
import '../../core/ui/streaming_prefs.dart';
import '../../l10n/l10n.dart';
import 'streaming_service_card.dart';

/// Home's streaming-service rail: a horizontal strip of service logos for the
/// user's country. Tapping one opens that service's catalogue.
///
/// Renders NOTHING when the region lists no services — a titled row with an
/// empty strip reads as broken, and this row ships enabled, so it has to
/// disappear on its own rather than leave a gap.
///
/// Logos are TMDB's own `logo_path`, served from its image CDN like any poster.
/// This browses a catalogue; it plays nothing.
class StreamingServicesRow extends StatefulWidget {
  const StreamingServicesRow({
    super.key,
    required this.onOpen,
    required this.onSeeAll,
    this.firstAutofocus = false,
  });

  final void Function(StreamingService) onOpen;
  final VoidCallback onSeeAll;

  /// Give the first card focus when the pane opens. Kept for API
  /// compatibility; Windows callers leave it false.
  final bool firstAutofocus;

  @override
  State<StreamingServicesRow> createState() => _StreamingServicesRowState();
}

class _StreamingServicesRowState extends State<StreamingServicesRow> {
  /// Enough to fill a rail twice over without making the first paint wait
  /// on a long tail nobody scrolls to.
  static const int _max = 12;

  /// Wide cards, each filled with the BRAND's own colour (read off the logo by
  /// [StreamingLogoTint]) with the square logo drawn on top. Because the fill
  /// is the logo's exact background colour, the two blend with no inner edge —
  /// which is what made every earlier attempt look like a box inside a box.
  static const double _tileW = 128;
  static const double _tileH = 70;

  late Future<List<StreamingService>> _future;

  @override
  void initState() {
    super.initState();
    _future = sl.isRegistered<StreamingProvidersService>()
        ? sl<StreamingProvidersService>().list(StreamingPrefs.region)
        : Future.value(const []);
  }

  @override
  Widget build(BuildContext context) {
    // The TV layout (bigger tiles, trailing See All card) never runs on
    // Windows, so only the desktop/phone layout remains.
    return FutureBuilder<List<StreamingService>>(
      future: _future,
      builder: (context, snap) {
        // Loading gets the app's own shimmer rather than a blank gap, so the
        // rail holds its space instead of shoving the rows below it down the
        // moment it arrives.
        if (snap.connectionState != ConnectionState.done) {
          return const RowSkeleton(itemWidth: _tileW, itemHeight: _tileH);
        }
        final all = snap.data ?? const <StreamingService>[];
        // Nothing for this region: collapse. A titled row with an empty strip
        // reads as broken, and this row ships enabled.
        if (all.isEmpty) return const SizedBox.shrink();
        final services = all.take(_max).toList();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Copies ContentRow's numbers, not an approximation — this row
            // sits between real ones and any drift shows.
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 26, 16, 14),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      context.l10n.streamingServices,
                      style: AppText.headline,
                    ),
                  ),
                  GestureDetector(
                    onTap: widget.onSeeAll,
                    behavior: HitTestBehavior.opaque,
                    child: Padding(
                      padding: const EdgeInsetsDirectional.only(start: 8),
                      child: Text(
                        context.l10n.seeAll,
                        style: AppText.caption.copyWith(
                          color: AppColors.accent,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            SizedBox(
              height: _tileH,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                clipBehavior: Clip.hardEdge,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                itemCount: services.length,
                separatorBuilder: (_, _) => const SizedBox(width: 12),
                itemBuilder: (context, i) => Align(
                  alignment: Alignment.topCenter,
                  child: StreamingServiceCard(
                    service: services[i],
                    width: _tileW,
                    height: _tileH,
                    autofocus: widget.firstAutofocus && i == 0,
                    onTap: () => widget.onOpen(services[i]),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
