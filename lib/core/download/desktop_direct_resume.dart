import 'dart:io';

import 'package:background_downloader/background_downloader.dart'
    show WindowsPartResume;
import 'package:path/path.dart' as p;

/// Windows only: finds and removes the resumable leftovers of a direct-file
/// (non-HLS, non-DASH) download.
///
/// The desktop download engine writes such a download into
/// `<video>.dlpart` with its server validators in `<video>.dlpart.json`
/// (see [WindowsPartResume]), and a multi-connection download keeps one
/// partial per chunk in the temp folder. A later attempt with the same file
/// name carries on with an HTTP Range request, so these files are what makes
/// a download survive a network drop, a pause, a retry or an app restart.
///
/// The manager asks [hasProgress] to decide whether a download the app closed
/// on should carry on by itself (and whether Retry keeps the same file name),
/// and calls [discard] when the user cancels or deletes the download.
class DesktopDirectResume {
  DesktopDirectResume._();

  /// The extensions a direct-file download can be saved with (the manager
  /// picks one from the link; a re-resolved link normally keeps it).
  static const List<String> extensions = [
    '.mp4',
    '.mkv',
    '.webm',
    '.mov',
    '.m4v',
  ];

  /// Every final file name a download named [stem] in [directory] can have.
  static List<String> candidatePaths(String directory, String stem) => [
    for (final ext in extensions) p.join(directory, '$stem$ext'),
  ];

  /// True when [directory] holds a non-empty partial of [stem] together
  /// with its validator file, i.e. something a new attempt can carry on.
  static Future<bool> hasProgress(String directory, String stem) async {
    for (final path in candidatePaths(directory, stem)) {
      final leftovers = WindowsPartResume.leftoversOf(path);
      try {
        final part = File(leftovers.first);
        if (await part.exists() &&
            await part.length() > 0 &&
            await File(leftovers.last).exists()) {
          return true;
        }
      } on FileSystemException {
        continue;
      }
    }
    return false;
  }

  /// True when [tempDirectory] holds progress of the multi-connection
  /// download [taskId]: a non-empty chunk partial (`zgchunk_<id>.*.dlpart`)
  /// with its validator file, or a finished chunk that kept its validators.
  /// Such a download never writes `<video>.dlpart`, so [hasProgress] alone
  /// would call it empty and a Retry or restart would begin at 0.
  static Future<bool> hasChunkProgress(
    String tempDirectory,
    String taskId,
  ) async {
    final prefix = WindowsPartResume.chunkPrefix(taskId);
    const part = '.dlpart';
    try {
      final dir = Directory(tempDirectory);
      if (!await dir.exists()) return false;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (!name.startsWith(prefix) || name.endsWith('.json')) continue;
        if (name.endsWith('.tmp')) continue;
        // `<chunk>.dlpart` (in progress) or `<chunk>` (finished): both are
        // only usable with `<chunk>.dlpart.json` beside them.
        final checkpoint = name.endsWith(part)
            ? '${entity.path}.json'
            : '${entity.path}$part.json';
        try {
          if (await entity.length() > 0 && await File(checkpoint).exists()) {
            return true;
          }
        } on FileSystemException {
          continue;
        }
      }
    } on FileSystemException {
      return false;
    }
    return false;
  }

  /// Removes the partials of [stem] in [directory] and, when [taskId] and
  /// [tempDirectory] are given, the chunk partials of that task. The finished
  /// video is never touched.
  ///
  /// A worker that is still stopping can hold a file open for a moment, so a
  /// file that cannot be deleted yet is tried again up to [attempts] times,
  /// [retryDelay] apart.
  static Future<void> discard(
    String directory,
    String stem, {
    String? taskId,
    String? tempDirectory,
    int attempts = 3,
    Duration retryDelay = const Duration(seconds: 2),
  }) async {
    for (var attempt = 0; attempt < attempts; attempt++) {
      var left = false;
      for (final path in candidatePaths(directory, stem)) {
        for (final leftover in [
          ...WindowsPartResume.leftoversOf(path),
          '${WindowsPartResume.leftoversOf(path).last}.tmp',
        ]) {
          try {
            final file = File(leftover);
            if (await file.exists()) await file.delete();
          } on FileSystemException {
            left = true;
          }
        }
      }
      if (taskId != null && tempDirectory != null) {
        await WindowsPartResume.removeChunkLeftovers(tempDirectory, taskId);
        if (await _hasChunkLeftovers(tempDirectory, taskId)) left = true;
      }
      if (!left) return;
      if (attempt + 1 < attempts) await Future<void>.delayed(retryDelay);
    }
  }

  /// Removes only the chunk partials of [taskId] in [tempDirectory] (used
  /// after a download finished, when its chunks are no longer needed).
  static Future<void> discardChunks(String tempDirectory, String taskId) =>
      WindowsPartResume.removeChunkLeftovers(tempDirectory, taskId);

  static Future<bool> _hasChunkLeftovers(
    String directory,
    String taskId,
  ) async {
    final prefix = WindowsPartResume.chunkPrefix(taskId);
    try {
      final dir = Directory(directory);
      if (!await dir.exists()) return false;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File && p.basename(entity.path).startsWith(prefix)) {
          return true;
        }
      }
    } on FileSystemException {
      return false;
    }
    return false;
  }
}
