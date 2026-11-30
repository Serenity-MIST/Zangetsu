/// Video file endings the torrent engines will stream. The same list the
/// Android engine uses (TorrentFileSelection.kt), so both pick the same file.
const List<String> torrentVideoExtensions = [
  '.mp4',
  '.mkv',
  '.avi',
  '.webm',
  '.mov',
  '.m4v',
  '.ts',
  '.flv',
];

/// Why [pickTorrentVideoFile] could not choose a file.
class TorrentFilePickError implements Exception {
  /// Creates the error with its short machine [code].
  const TorrentFilePickError(this.code);

  /// `bad_file_index`, `not_a_video_file` or `no_video_in_torrent`.
  final String code;

  @override
  String toString() => 'TorrentFilePickError($code)';
}

/// Whether [name] ends in one of [torrentVideoExtensions].
bool isTorrentVideoName(String name) {
  final lower = name.toLowerCase();
  return torrentVideoExtensions.any(lower.endsWith);
}

/// Index of the file to stream from a torrent's file list.
///
/// [requestedIndex] (an addon's `fileIdx`, zero included) wins when it names
/// a video file; otherwise the largest video file is chosen. Throws
/// [TorrentFilePickError] when neither works, mirroring the Android engine.
int pickTorrentVideoFile(
  List<({String name, int length})> files, {
  int? requestedIndex,
}) {
  if (requestedIndex != null) {
    if (requestedIndex < 0 || requestedIndex >= files.length) {
      throw const TorrentFilePickError('bad_file_index');
    }
    if (!isTorrentVideoName(files[requestedIndex].name)) {
      throw const TorrentFilePickError('not_a_video_file');
    }
    return requestedIndex;
  }
  var best = -1;
  var bestSize = -1;
  for (var i = 0; i < files.length; i++) {
    final f = files[i];
    if (isTorrentVideoName(f.name) && f.length > bestSize) {
      best = i;
      bestSize = f.length;
    }
  }
  if (best < 0) throw const TorrentFilePickError('no_video_in_torrent');
  return best;
}

/// MIME type mpv is told for a streamed torrent file, from its [name].
String torrentVideoContentType(String name) {
  final lower = name.toLowerCase();
  if (lower.endsWith('.mkv')) return 'video/x-matroska';
  if (lower.endsWith('.webm')) return 'video/webm';
  if (lower.endsWith('.avi')) return 'video/x-msvideo';
  if (lower.endsWith('.mov')) return 'video/quicktime';
  if (lower.endsWith('.ts')) return 'video/mp2t';
  if (lower.endsWith('.flv')) return 'video/x-flv';
  if (lower.endsWith('.mp4') || lower.endsWith('.m4v')) return 'video/mp4';
  return 'application/octet-stream';
}
