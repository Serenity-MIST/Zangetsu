import 'package:flutter/foundation.dart';

import '../models/video_source.dart';
import 'torrent_service.dart';
import 'torrent_util.dart';

/// Windows: how long a torrent's local stream
/// may go without a first frame once the player opened it, before the player
/// stops it and moves on. The normal 30 s start window plus the desktop
/// engine's 45 s stall timeout ([DesktopTorrentService.stallTimeout]).
const Duration kDesktopTorrentStartWindow = Duration(seconds: 75);

/// Windows: mpv errors this soon after the
/// local stream was opened may still belong to the link played before, so
/// they never give the torrent up (the start window still does).
const Duration kDesktopTorrentErrorSettle = Duration(seconds: 2);

/// The message shown when a torrent could not be streamed (no metadata, no
/// peers, a stall, or the local stream never played).
const String kTorrentStreamFailedMessage =
    "Couldn't stream this torrent — no peers or it timed out. "
    'Try another source.';

/// True on Windows, where torrent and magnet links always play through the
/// desktop engine ([DesktopTorrentService]), with no setting to turn it off
/// (like Android's native engine). Always false on phone, TV, iOS and the
/// web, whose torrent handling does not go through this engine.
bool get desktopTorrentEngineOn =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

/// True when [source] is a torrent or magnet link that the Windows desktop
/// torrent engine will stream (see [desktopTorrentEngineOn]).
bool isDesktopEngineTorrent(VideoSource source) =>
    desktopTorrentEngineOn &&
    (source.container == SourceContainer.torrent || isTorrentUrl(source.url));

/// Starts streaming the torrent [source] through [service] (the platform's
/// [TorrentService]) and returns the torrent id with the playable source:
/// the engine's local http url treated as a plain progressive file (mp4
/// tuning, no headers), keeping [source]'s quality, label, audio and subs.
/// Throws whatever [TorrentService.startStream] throws.
Future<({String id, VideoSource source})> startTorrentPlayback(
  TorrentService service,
  VideoSource source, {
  required bool allowMobileData,
}) async {
  final t = await service.startStream(
    source.url,
    allowMobileData: allowMobileData,
    fileIndex: source.torrentFileIndex,
  );
  return (
    id: t.id,
    source: VideoSource(
      url: t.localUrl,
      quality: source.quality,
      label: source.label,
      container: SourceContainer.mp4,
      kind: source.kind,
      audioLang: source.audioLang,
      subtitles: source.subtitles,
    ),
  );
}

/// What the Windows player does with a torrent the desktop engine could not
/// stream.
enum DesktopTorrentFallback {
  /// Say it failed and stay on it: the viewer picked this link by hand.
  showMessage,

  /// Move on quietly to the next link or source; the message shows only
  /// when nothing is left.
  nextSource,
}

/// A torrent the viewer picked by hand ([byHand]) says that it failed; one
/// reached by the automatic pick or a failover moves on to the next source.
DesktopTorrentFallback desktopTorrentFallback({required bool byHand}) => byHand
    ? DesktopTorrentFallback.showMessage
    : DesktopTorrentFallback.nextSource;

/// Whether the Windows player gives up the torrent it is opening.
///
/// Only where the desktop engine streams torrents ([engineOn]: Windows), for
/// a torrent open that is
/// still being watched ([watching]) and has not shown a first frame
/// ([started]): a torrent that is already playing never fails over, since
/// buffering while pieces arrive is normal. [error] is null when the start
/// window ran out (always gives up); an mpv error gives up unless it is
/// [harmless] or arrived within [kDesktopTorrentErrorSettle] of the open
/// ([sinceOpen]).
bool shouldLeaveDesktopTorrent({
  required bool engineOn,
  required bool watching,
  required bool started,
  String? error,
  bool harmless = false,
  Duration sinceOpen = Duration.zero,
}) {
  if (!engineOn || !watching || started) return false;
  if (error == null) return true;
  if (harmless) return false;
  return sinceOpen >= kDesktopTorrentErrorSettle;
}
