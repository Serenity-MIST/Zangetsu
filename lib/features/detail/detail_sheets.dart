// Source picker and download sheets.
part of 'detail_screen.dart';

/// A readable name for a source row. Providers like 4khdhub set a rich [label];
/// AllAnime sets neither label nor quality, so fall back to the host (or a
/// numbered server) instead of rendering a blank row.
String _sourceName(AppLocalizations l10n, VideoSource s, int index) {
  final l = s.label?.trim();
  if (l != null && l.isNotEmpty) return l;
  final q = s.quality?.trim();
  if (q != null && q.isNotEmpty) return q;
  final host = (Uri.tryParse(s.url)?.host ?? '').replaceFirst('www.', '');
  return host.isNotEmpty
      ? l10n.serverWithHost(index + 1, host)
      : l10n.serverNumber(index + 1);
}

// Server/mirror picker (CloudStream-style) — resolves the episode's sources
// and lists them so the user downloads a specific, real link. Returns the
// chosen VideoSource via pop. HLS sources are shown disabled (phase 2).
typedef _SingleDownloadChoice = SingleEpisodeDownloadChoice;


class _ThumbnailProgressBar extends StatelessWidget {
  const _ThumbnailProgressBar({required this.fraction});
  final double fraction;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 4,
      child: Stack(
        children: [
          const ColoredBox(color: Color(0x80000000), child: SizedBox.expand()),
          FractionallySizedBox(
            widthFactor: fraction,
            alignment: AlignmentDirectional.centerStart,
            child: ColoredBox(color: AppColors.accent),
          ),
        ],
      ),
    );
  }
}
