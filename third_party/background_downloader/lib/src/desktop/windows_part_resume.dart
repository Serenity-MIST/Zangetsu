import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Windows only: keeps a direct-file download's bytes on disk so a later
/// attempt carries on with an HTTP `Range` request instead of starting at 0.
///
/// The desktop worker normally writes into a randomly named file in the
/// system temp folder, and only keeps it (with in-memory resume data) for an
/// engine pause or an engine retry. Once retries ran out, the app retried the
/// download, or the app restarted, the bytes were lost and the download began
/// again from 0.
///
/// On Windows the worker instead writes into `<target>.dlpart`, beside the
/// final file, and records the server's validators in `<target>.dlpart.json`
/// (total length, ETag, Last-Modified and the requested byte range; never the
/// link, which can carry a signed token). Any later attempt for the same file
/// name sends `Range: bytes=<bytes on disk>-` and keeps the bytes only when
/// the server answers `206` for exactly that offset and the validators still
/// match; otherwise the leftovers are thrown away and the file starts at 0.
///
/// macOS, Linux, Android and iOS never take this path.
class WindowsPartResume {
  WindowsPartResume._();

  /// True when the desktop worker should use the resumable `.dlpart` files.
  /// Windows only; tests may switch it on elsewhere.
  static bool enabled = Platform.isWindows;

  /// Suffix of the partial file kept beside the final file.
  static const String partSuffix = '.dlpart';

  /// Suffix (after [partSuffix]) of the validator file beside the partial.
  static const String checkpointSuffix = '.json';

  /// The partial file for the final file at [filePath].
  static String partPath(String filePath) => '$filePath$partSuffix';

  /// The validator file for the partial at [partPath].
  static String checkpointPath(String partPath) => '$partPath$checkpointSuffix';

  /// Every leftover a download of [filePath] can have: the partial and its
  /// validator file. The finished file itself is not in the list.
  static List<String> leftoversOf(String filePath) {
    final part = partPath(filePath);
    return [part, checkpointPath(part)];
  }

  /// A stable file name for one chunk of a multi-connection download, so a
  /// later attempt with the same layout finds the chunk it saved before.
  /// [parentTaskId] is the parent download's id; only file-name-safe
  /// characters are kept from it.
  static String chunkFilename(String parentTaskId, int fromByte, int toByte) =>
      '${chunkPrefix(parentTaskId)}$fromByte-$toByte';

  /// The file name prefix every chunk of [parentTaskId] starts with.
  static String chunkPrefix(String parentTaskId) =>
      'zgchunk_${parentTaskId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_')}.';

  /// True when [filePath] is a chunk of a multi-connection download (named
  /// by [chunkFilename]). A finished chunk keeps its validator file, so a
  /// later attempt can reuse it instead of fetching it again.
  static bool isChunkFile(String filePath) =>
      p.basename(filePath).startsWith('zgchunk_');

  /// A chunk finished by an earlier attempt: the file at [filePath] holding
  /// exactly [expectedLength] bytes, together with the checkpoint it was
  /// fetched with (kept by [promote]). A partial that already holds every
  /// byte is promoted to the finished name first. Null when there is no
  /// such chunk; a finished file of the wrong length is removed.
  static Future<({PartCheckpoint checkpoint, int bytes})?> readFinishedChunk(
    String filePath,
    int expectedLength,
  ) async {
    final part = partPath(filePath);
    final checkpointFile = checkpointPath(part);
    try {
      final done = File(filePath);
      if (await done.exists()) {
        final length = await done.length();
        final checkpoint = await PartCheckpoint.read(checkpointFile);
        if (length == expectedLength && checkpoint != null) {
          return (checkpoint: checkpoint, bytes: length);
        }
        // Another layout, or no way to check it: fetch it again.
        await done.delete();
        return null;
      }
      final partial = File(part);
      if (await partial.exists() && await partial.length() == expectedLength) {
        final checkpoint = await PartCheckpoint.read(checkpointFile);
        if (checkpoint == null) return null;
        await promote(part, filePath, keepCheckpoint: true);
        return (checkpoint: checkpoint, bytes: expectedLength);
      }
    } on FileSystemException {
      return null;
    }
    return null;
  }

  /// Deletes a finished chunk at [filePath] and its kept validator file.
  /// Best effort.
  static Future<void> discardFinished(String filePath) async {
    for (final path in [filePath, checkpointPath(partPath(filePath))]) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } on FileSystemException {
        // Locked or already gone: the next attempt checks it again.
      }
    }
  }

  /// Deletes the chunk files (and their partials) of [parentTaskId] in
  /// [directory] whose names are not in [keep]. Best effort; returns how many
  /// files were removed.
  static Future<int> removeChunkLeftovers(
    String directory,
    String parentTaskId, {
    Set<String> keep = const {},
  }) async {
    final prefix = chunkPrefix(parentTaskId);
    var removed = 0;
    try {
      final dir = Directory(directory);
      if (!await dir.exists()) return 0;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (!name.startsWith(prefix)) continue;
        final base = name.endsWith(partSuffix + checkpointSuffix)
            ? name.substring(
                0,
                name.length - partSuffix.length - checkpointSuffix.length,
              )
            : name.endsWith(partSuffix)
                ? name.substring(0, name.length - partSuffix.length)
                : name;
        if (keep.contains(base)) continue;
        try {
          await entity.delete();
          removed++;
        } on FileSystemException {
          // Still open by a worker that is stopping; a later pass gets it.
        }
      }
    } on FileSystemException {
      return removed;
    }
    return removed;
  }

  /// Deletes the partial at [partPath] and its validator file. Best effort.
  static Future<void> discard(String partPath) async {
    for (final path in [partPath, checkpointPath(partPath)]) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } on FileSystemException {
        // Locked or already gone: the next attempt validates it anyway.
      }
    }
  }

  /// The checkpoint saved beside [partPath] together with the number of bytes
  /// actually on disk, or null when there is nothing safe to carry on from
  /// (no partial, an empty one, or no readable validator file). A partial
  /// without validators cannot be trusted and is removed.
  static Future<({PartCheckpoint checkpoint, int bytes})?> readResumable(
    String partPath,
  ) async {
    try {
      final part = File(partPath);
      if (!await part.exists()) {
        // A validator without bytes is useless.
        await discard(partPath);
        return null;
      }
      final bytes = await part.length();
      final checkpoint = await PartCheckpoint.read(checkpointPath(partPath));
      if (bytes <= 0 || checkpoint == null) {
        await discard(partPath);
        return null;
      }
      // More bytes than the range holds means the file is not ours.
      final expected = checkpoint.expectedLength;
      if (expected != null && bytes > expected) {
        await discard(partPath);
        return null;
      }
      return (checkpoint: checkpoint, bytes: bytes);
    } on FileSystemException {
      return null;
    }
  }

  /// The `If-Range` value to send with a resume request: a strong ETag, else
  /// the Last-Modified date, else null (then only the checks in
  /// [resumeMatches] guard the bytes).
  static String? ifRangeFor(PartCheckpoint checkpoint) {
    final tag = checkpoint.eTag;
    if (tag != null && tag.isNotEmpty && !tag.startsWith('W/')) return tag;
    final modified = checkpoint.lastModified;
    if (modified != null && modified.isNotEmpty) return modified;
    return null;
  }

  /// True when a response to a resume request may be appended to the saved
  /// partial: status 206, a `Content-Range` that starts at [requestedStart]
  /// (absolute byte offset in the file), the same total length, and no
  /// changed ETag or Last-Modified. [headers] use lowercase names, as the
  /// http package gives them.
  static bool resumeMatches({
    required PartCheckpoint checkpoint,
    required int statusCode,
    required Map<String, String> headers,
    required int requestedStart,
  }) {
    if (statusCode != 206) return false;
    final range = parseContentRange(headers['content-range']);
    if (range == null || range.start != requestedStart) return false;
    final savedTotal = checkpoint.total;
    if (savedTotal != null &&
        range.total != null &&
        savedTotal != range.total) {
      return false;
    }
    // A missing header is not proof of a change (some mirrors drop it), but
    // a different value is.
    final tag = headers['etag'];
    if (checkpoint.eTag != null && tag != null && tag != checkpoint.eTag) {
      return false;
    }
    final modified = headers['last-modified'];
    if (checkpoint.lastModified != null &&
        modified != null &&
        modified != checkpoint.lastModified) {
      return false;
    }
    return true;
  }

  /// Builds the checkpoint for a fresh (or freshly validated) response.
  /// [rangeStart] / [rangeEnd] are the byte range this task asked for (0 and
  /// null for a whole file). Returns null when the server gives no way to
  /// resume (no `Accept-Ranges: bytes` and no 206).
  static PartCheckpoint? checkpointFor({
    required int statusCode,
    required Map<String, String> headers,
    required int rangeStart,
    required int? rangeEnd,
  }) {
    final acceptsRanges = statusCode == 206 ||
        (headers['accept-ranges'] ?? '').toLowerCase().contains('bytes');
    if (!acceptsRanges) return null;
    int? total;
    if (statusCode == 206) {
      total = parseContentRange(headers['content-range'])?.total;
    } else {
      total = int.tryParse(headers['content-length'] ?? '');
    }
    return PartCheckpoint(
      total: total,
      eTag: headers['etag'],
      lastModified: headers['last-modified'],
      rangeStart: rangeStart,
      rangeEnd: rangeEnd,
    );
  }

  /// Parses `bytes <start>-<end>/<total|*>`. Null when it is not that shape.
  static ({int start, int end, int? total})? parseContentRange(String? value) {
    if (value == null) return null;
    final match = RegExp(
      r'bytes\s+(\d+)-(\d+)/(\d+|\*)',
    ).firstMatch(value.trim());
    if (match == null) return null;
    return (
      start: int.parse(match.group(1)!),
      end: int.parse(match.group(2)!),
      total: int.tryParse(match.group(3)!),
    );
  }

  /// Moves a completed partial to [filePath], replacing an older file there,
  /// then removes the validator file (unless [keepCheckpoint], used for a
  /// chunk so a later attempt can check and reuse it, see
  /// [readFinishedChunk]). Falls back to copy + delete when a rename is not
  /// possible.
  static Future<void> promote(
    String partPath,
    String filePath, {
    bool keepCheckpoint = false,
  }) async {
    final target = File(filePath);
    await target.parent.create(recursive: true);
    if (await target.exists()) await target.delete();
    try {
      await File(partPath).rename(filePath);
    } on FileSystemException {
      await File(partPath).copy(filePath);
      try {
        await File(partPath).delete();
      } on FileSystemException {
        // A leftover partial is replaced by the next download of this name.
      }
    }
    if (keepCheckpoint) return;
    try {
      final checkpoint = File(checkpointPath(partPath));
      if (await checkpoint.exists()) await checkpoint.delete();
    } on FileSystemException {
      // Harmless: without its partial it is discarded on the next start.
    }
  }
}

/// What a partial download was fetched against, saved next to its bytes.
///
/// No URL is stored: a re-resolved link for the same file is fine as long as
/// the server still describes the same file.
class PartCheckpoint {
  /// Creates a checkpoint.
  const PartCheckpoint({
    required this.total,
    required this.eTag,
    required this.lastModified,
    required this.rangeStart,
    required this.rangeEnd,
  });

  /// Total size of the whole remote file, when the server said.
  final int? total;

  /// The ETag the bytes were fetched with.
  final String? eTag;

  /// The Last-Modified date the bytes were fetched with.
  final String? lastModified;

  /// First byte (absolute) of the range this task downloads.
  final int rangeStart;

  /// Last byte (absolute, inclusive) of the range, or null for "to the end".
  final int? rangeEnd;

  /// How many bytes the partial holds once complete, when known.
  int? get expectedLength {
    final end = rangeEnd ?? (total == null ? null : total! - 1);
    if (end == null) return null;
    return end - rangeStart + 1;
  }

  /// JSON form written to disk.
  Map<String, dynamic> toJson() => {
        'v': 1,
        'total': total,
        'etag': eTag,
        'lastModified': lastModified,
        'rangeStart': rangeStart,
        'rangeEnd': rangeEnd,
      };

  /// Reads the JSON form; null for anything malformed.
  static PartCheckpoint? fromJson(Object? json) {
    if (json is! Map || json['v'] != 1) return null;
    final start = json['rangeStart'];
    if (start is! int) return null;
    final total = json['total'];
    final end = json['rangeEnd'];
    final tag = json['etag'];
    final modified = json['lastModified'];
    return PartCheckpoint(
      total: total is int ? total : null,
      eTag: tag is String ? tag : null,
      lastModified: modified is String ? modified : null,
      rangeStart: start,
      rangeEnd: end is int ? end : null,
    );
  }

  /// Reads the checkpoint at [path]; null when missing or unreadable.
  static Future<PartCheckpoint?> read(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return null;
      return fromJson(jsonDecode(await file.readAsString()));
    } catch (_) {
      return null;
    }
  }

  /// Writes this checkpoint to [path] (via a temp file and a rename, so a
  /// crash never leaves half a file).
  Future<void> write(String path) async {
    final tmp = File('$path.tmp');
    await tmp.writeAsString(jsonEncode(toJson()), flush: true);
    final target = File(path);
    if (await target.exists()) await target.delete();
    await tmp.rename(path);
  }
}
