import 'package:flutter/foundation.dart';

import '../models/video_source.dart';
import '../torrent/torrent_util.dart';

/// True where torrent and magnet links cannot play at all: Windows desktop.
///
/// Android streams torrents through its native libtorrent engine; the Windows
/// runner has no torrent engine, so such a link is a dead end there. Phone,
/// TV and every other platform answer false and keep their torrent handling.
bool get desktopTorrentsUnplayable =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

/// True when [source] is a torrent or magnet link that cannot play here (see
/// [desktopTorrentsUnplayable]). Always false off Windows.
bool isDesktopUnplayableTorrent(VideoSource source) =>
    desktopTorrentsUnplayable &&
    (source.container == SourceContainer.torrent || isTorrentUrl(source.url));

/// [sources] without the links that cannot play here (see
/// [isDesktopUnplayableTorrent]). The very same list off Windows.
List<VideoSource> withoutDesktopTorrents(List<VideoSource> sources) {
  if (!desktopTorrentsUnplayable) return sources;
  if (!sources.any(isDesktopUnplayableTorrent)) return sources;
  return sources.where((s) => !isDesktopUnplayableTorrent(s)).toList();
}
