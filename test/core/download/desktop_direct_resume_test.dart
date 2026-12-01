import 'dart:io';

import 'package:background_downloader/background_downloader.dart'
    show WindowsPartResume;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:watch_app/core/download/desktop_direct_resume.dart';

void main() {
  late Directory videos;
  late Directory temp;
  const stem = 'Da_Wang_Roaming_E3_1080p_0123456789abcdef0123456789abcdef';

  setUp(() async {
    videos = await Directory.systemTemp.createTemp('zg_direct_videos_');
    temp = await Directory.systemTemp.createTemp('zg_direct_temp_');
  });

  tearDown(() async {
    for (final dir in [videos, temp]) {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
  });

  test('progress needs a non-empty partial and its validator file', () async {
    expect(await DesktopDirectResume.hasProgress(videos.path, stem), isFalse);
    final video = p.join(videos.path, '$stem.mkv');
    final leftovers = WindowsPartResume.leftoversOf(video);
    await File(leftovers.first).writeAsBytes([]);
    await File(leftovers.last).writeAsString('{}');
    expect(await DesktopDirectResume.hasProgress(videos.path, stem), isFalse);
    await File(leftovers.first).writeAsBytes([1, 2, 3]);
    expect(await DesktopDirectResume.hasProgress(videos.path, stem), isTrue);
    // Another episode's partial never counts for this one.
    expect(
      await DesktopDirectResume.hasProgress(videos.path, '${stem}x'),
      isFalse,
    );
  });

  test('chunk progress: a multi-connection download is resumable from its '
      'chunk partials in the temp folder', () async {
    const id = 'download_1';
    expect(await DesktopDirectResume.hasChunkProgress(temp.path, id), isFalse);
    final chunk = p.join(
      temp.path,
      WindowsPartResume.chunkFilename(id, 0, 999),
    );
    final part = WindowsPartResume.partPath(chunk);
    final checkpoint = WindowsPartResume.checkpointPath(part);
    // A partial without validators cannot be trusted.
    await File(part).writeAsBytes([1, 2, 3]);
    expect(await DesktopDirectResume.hasChunkProgress(temp.path, id), isFalse);
    // An empty partial holds nothing to carry on.
    await File(checkpoint).writeAsString('{}');
    await File(part).writeAsBytes([]);
    expect(await DesktopDirectResume.hasChunkProgress(temp.path, id), isFalse);
    await File(part).writeAsBytes([1, 2, 3]);
    expect(await DesktopDirectResume.hasChunkProgress(temp.path, id), isTrue);
    // Another download's chunks never count ("download_10" is not "download_1").
    expect(
      await DesktopDirectResume.hasChunkProgress(temp.path, 'download_10'),
      isFalse,
    );
  });

  test(
    'chunk progress: a finished chunk that kept its validators counts',
    () async {
      const id = 'download_2';
      final chunk = p.join(
        temp.path,
        WindowsPartResume.chunkFilename(id, 1000, 1999),
      );
      await File(chunk).writeAsBytes(List<int>.filled(1000, 7));
      expect(
        await DesktopDirectResume.hasChunkProgress(temp.path, id),
        isFalse,
      );
      await File(
        WindowsPartResume.checkpointPath(WindowsPartResume.partPath(chunk)),
      ).writeAsString('{}');
      expect(await DesktopDirectResume.hasChunkProgress(temp.path, id), isTrue);
    },
  );

  test('discard removes partials and chunks but never the video', () async {
    final video = File(p.join(videos.path, '$stem.mp4'));
    await video.writeAsBytes([9]);
    for (final leftover in WindowsPartResume.leftoversOf(video.path)) {
      await File(leftover).writeAsString('x');
    }
    final chunk = WindowsPartResume.chunkFilename('download_1', 0, 9);
    final otherChunk = WindowsPartResume.chunkFilename('download_2', 0, 9);
    await File(p.join(temp.path, '$chunk.dlpart')).writeAsString('x');
    await File(p.join(temp.path, otherChunk)).writeAsString('x');

    await DesktopDirectResume.discard(
      videos.path,
      stem,
      taskId: 'download_1',
      tempDirectory: temp.path,
      retryDelay: Duration.zero,
    );

    expect(video.existsSync(), isTrue);
    for (final leftover in WindowsPartResume.leftoversOf(video.path)) {
      expect(File(leftover).existsSync(), isFalse);
    }
    expect(File(p.join(temp.path, '$chunk.dlpart')).existsSync(), isFalse);
    expect(File(p.join(temp.path, otherChunk)).existsSync(), isTrue);
  });
}
