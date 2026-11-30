import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/src/desktop/desktop_downloader.dart';
import 'package:background_downloader/src/desktop/download_isolate.dart';
import 'package:background_downloader/src/desktop/isolate.dart' as worker;
import 'package:background_downloader/src/desktop/windows_part_resume.dart';
import 'package:flutter_test/flutter_test.dart';

/// A tiny local file server that can cut a transfer short, ignore Range, or
/// pretend the file changed, to drive the desktop worker through the
/// Windows resume path without any real host.
class _FileServer {
  _FileServer(this.body);

  /// The file the server hands out.
  List<int> body;

  /// The ETag sent with every answer.
  String eTag = '"v1"';

  /// When set, the next answer stops after this many body bytes.
  int? cutAfter;

  /// When true, Range is ignored (always 200 with the whole file).
  bool ignoreRange = false;

  /// The Range header of every request, in order ('' when absent).
  final ranges = <String>[];

  late final HttpServer _server;

  /// The address of the served file.
  String get url => 'http://127.0.0.1:${_server.port}/episode.mp4';

  /// Starts listening on a free loopback port.
  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  /// Stops the server.
  Future<void> stop() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final range = request.headers.value('range') ?? '';
    ranges.add(range);
    final response = request.response;
    response.headers.set('accept-ranges', 'bytes');
    response.headers.set('etag', eTag);
    var start = 0;
    var end = body.length - 1;
    final ifRange = request.headers.value('if-range');
    final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
    final honour =
        match != null && !ignoreRange && (ifRange == null || ifRange == eTag);
    if (honour) {
      start = int.parse(match.group(1)!);
      if (match.group(2)!.isNotEmpty) end = int.parse(match.group(2)!);
      response.statusCode = 206;
      response.headers.set('content-range', 'bytes $start-$end/${body.length}');
    } else {
      response.statusCode = 200;
    }
    final slice = body.sublist(start, end + 1);
    response.contentLength = slice.length;
    final cut = cutAfter;
    cutAfter = null;
    if (cut != null && cut < slice.length) {
      // Headers promise the whole slice; the connection then drops.
      final socket = await response.detachSocket();
      socket.add(slice.sublist(0, cut));
      await socket.flush();
      socket.destroy();
      return;
    }
    response.add(slice);
    await response.close();
  }
}

/// Resets the worker's per-isolate globals, as a fresh isolate would have.
void _freshWorker() {
  worker.bytesTotal = 0;
  worker.startByte = 0;
  worker.isPaused = false;
  worker.isCanceled = false;
  worker.taskException = null;
  worker.responseBody = null;
  worker.responseHeaders = null;
  worker.responseStatusCode = null;
  worker.lastProgressUpdate = 0;
  worker.bytesTotalAtLastProgressUpdate = 0;
  worker.nextProgressUpdateTime = DateTime.fromMillisecondsSinceEpoch(0);
  taskRangeStartByte = 0;
  eTagHeader = null;
}

/// Runs one worker attempt for [task] and returns its final status.
Future<TaskStatus> _attempt(DownloadTask task) async {
  _freshWorker();
  final port = ReceivePort();
  final statuses = <TaskStatus>[];
  final sub = port.listen((message) {
    if (message case ('statusUpdate', _, TaskStatus status, _, _, _, _, _, _)) {
      statuses.add(status);
    }
  });
  await doDownloadTask(
    task,
    null,
    false,
    const Duration(seconds: 10),
    port.sendPort,
  );
  // Let the last message arrive.
  await Future<void>.delayed(const Duration(milliseconds: 50));
  await sub.cancel();
  port.close();
  return statuses.isEmpty ? TaskStatus.failed : statuses.last;
}

void main() {
  late Directory dir;
  late _FileServer server;
  final random = Random(7);
  final body = List<int>.generate(3 * 1024 * 1024, (_) => random.nextInt(256));

  setUp(() async {
    WindowsPartResume.enabled = true;
    DesktopDownloader.setHttpClient(const Duration(seconds: 10), {}, false);
    dir = await Directory.systemTemp.createTemp('zg_part_resume_');
    server = _FileServer(body);
    await server.start();
  });

  tearDown(() async {
    WindowsPartResume.enabled = Platform.isWindows;
    await server.stop();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  DownloadTask taskFor({
    Map<String, String> headers = const {},
    String filename = 'episode.mp4',
  }) => DownloadTask(
    url: server.url,
    filename: filename,
    directory: dir.path,
    baseDirectory: BaseDirectory.root,
    headers: headers,
    updates: Updates.statusAndProgress,
    allowPause: true,
  );

  String target() => '${dir.path}${Platform.pathSeparator}episode.mp4';

  test('a dropped transfer keeps its bytes and the next attempt continues '
      'them with a Range request', () async {
    server.cutAfter = 1024 * 1024;
    expect(await _attempt(taskFor()), TaskStatus.failed);
    final part = File(WindowsPartResume.partPath(target()));
    expect(await part.length(), 1024 * 1024);
    expect(
      await File(WindowsPartResume.checkpointPath(part.path)).exists(),
      isTrue,
    );
    expect(File(target()).existsSync(), isFalse);

    expect(await _attempt(taskFor()), TaskStatus.complete);
    expect(server.ranges.last, 'bytes=${1024 * 1024}-');
    expect(await File(target()).readAsBytes(), body);
    expect(part.existsSync(), isFalse);
    expect(
      File(WindowsPartResume.checkpointPath(part.path)).existsSync(),
      isFalse,
    );
  });

  test('a server that ignores Range starts the file again from 0', () async {
    server.cutAfter = 512 * 1024;
    expect(await _attempt(taskFor()), TaskStatus.failed);
    server.ignoreRange = true;
    expect(await _attempt(taskFor()), TaskStatus.complete);
    expect(await File(target()).readAsBytes(), body);
  });

  test('a changed file (new ETag) is downloaded again from 0', () async {
    server.cutAfter = 700 * 1024;
    expect(await _attempt(taskFor()), TaskStatus.failed);
    final changed = List<int>.generate(body.length, (i) => (i * 31) & 0xff);
    server
      ..body = changed
      ..eTag = '"v2"';
    expect(await _attempt(taskFor()), TaskStatus.complete);
    expect(await File(target()).readAsBytes(), changed);
  });

  test('a changed length is never stitched onto the old bytes', () async {
    server.cutAfter = 600 * 1024;
    expect(await _attempt(taskFor()), TaskStatus.failed);
    // Same ETag (a careless CDN) but a different file size.
    final longer = [...body, ...List<int>.filled(4096, 1)];
    server.body = longer;
    expect(await _attempt(taskFor()), TaskStatus.complete);
    expect(await File(target()).readAsBytes(), longer);
  });

  test(
    'one chunk of a multi-connection download resumes inside its range',
    () async {
      const from = 1000000;
      const to = 2999999;
      final headers = {'Range': 'bytes=$from-$to'};
      server.cutAfter = 300000;
      expect(await _attempt(taskFor(headers: headers)), TaskStatus.failed);
      expect(await _attempt(taskFor(headers: headers)), TaskStatus.complete);
      expect(server.ranges.last, 'bytes=${from + 300000}-$to');
      expect(await File(target()).readAsBytes(), body.sublist(from, to + 1));
    },
  );

  test('a finished chunk keeps its validators and a later attempt only '
      'checks it with a one-byte request', () async {
    const from = 1000000;
    const to = 1999999;
    final name = WindowsPartResume.chunkFilename('task_1', from, to);
    final chunk = '${dir.path}${Platform.pathSeparator}$name';
    final headers = {'Range': 'bytes=$from-$to'};
    expect(
      await _attempt(taskFor(headers: headers, filename: name)),
      TaskStatus.complete,
    );
    final checkpoint = WindowsPartResume.checkpointPath(
      WindowsPartResume.partPath(chunk),
    );
    expect(File(checkpoint).existsSync(), isTrue);
    server.ranges.clear();

    expect(
      await _attempt(taskFor(headers: headers, filename: name)),
      TaskStatus.complete,
    );
    expect(server.ranges, ['bytes=$to-$to']);
    expect(await File(chunk).readAsBytes(), body.sublist(from, to + 1));
  });

  test('a finished chunk of a changed file is fetched again', () async {
    const from = 0;
    const to = 999999;
    final name = WindowsPartResume.chunkFilename('task_2', from, to);
    final chunk = '${dir.path}${Platform.pathSeparator}$name';
    final headers = {'Range': 'bytes=$from-$to'};
    expect(
      await _attempt(taskFor(headers: headers, filename: name)),
      TaskStatus.complete,
    );
    final changed = List<int>.generate(body.length, (i) => (i * 7) & 0xff);
    server
      ..body = changed
      ..eTag = '"v2"';
    expect(
      await _attempt(taskFor(headers: headers, filename: name)),
      TaskStatus.complete,
    );
    expect(await File(chunk).readAsBytes(), changed.sublist(from, to + 1));
  });

  test('a partial that already holds every byte is finished without '
      'downloading it again', () async {
    final part = WindowsPartResume.partPath(target());
    await File(part).writeAsBytes(body);
    await PartCheckpoint(
      total: body.length,
      eTag: server.eTag,
      lastModified: null,
      rangeStart: 0,
      rangeEnd: null,
    ).write(WindowsPartResume.checkpointPath(part));

    expect(await _attempt(taskFor()), TaskStatus.complete);
    // Only the last byte was asked for, never `bytes=<total>-` (a 416).
    expect(server.ranges, ['bytes=${body.length - 1}-${body.length - 1}']);
    expect(await File(target()).readAsBytes(), body);
    expect(File(part).existsSync(), isFalse);
  });

  test(
    'without the Windows switch the upstream temp-file flow is used',
    () async {
      WindowsPartResume.enabled = false;
      server.cutAfter = 1024 * 1024;
      // The upstream flow writes to the system temp folder, never .dlpart.
      await _attempt(taskFor()).catchError((Object _) => TaskStatus.failed);
      expect(File(WindowsPartResume.partPath(target())).existsSync(), isFalse);
    },
  );

  group('WindowsPartResume helpers', () {
    const checkpoint = PartCheckpoint(
      total: 1000,
      eTag: '"a"',
      lastModified: 'Wed, 01 Nov 2026 10:00:00 GMT',
      rangeStart: 0,
      rangeEnd: null,
    );

    test('resumeMatches needs 206 at the asked offset with the same file', () {
      bool matches(int status, Map<String, String> headers) =>
          WindowsPartResume.resumeMatches(
            checkpoint: checkpoint,
            statusCode: status,
            headers: headers,
            requestedStart: 400,
          );
      expect(matches(206, {'content-range': 'bytes 400-999/1000'}), isTrue);
      expect(matches(200, {'content-length': '1000'}), isFalse);
      expect(matches(206, {'content-range': 'bytes 0-999/1000'}), isFalse);
      expect(matches(206, {'content-range': 'bytes 400-1099/1100'}), isFalse);
      expect(
        matches(206, {'content-range': 'bytes 400-999/1000', 'etag': '"b"'}),
        isFalse,
      );
      expect(
        matches(206, {
          'content-range': 'bytes 400-999/1000',
          'last-modified': 'Thu, 02 Nov 2026 10:00:00 GMT',
        }),
        isFalse,
      );
    });

    test('If-Range prefers a strong ETag, then Last-Modified', () {
      expect(WindowsPartResume.ifRangeFor(checkpoint), '"a"');
      const weak = PartCheckpoint(
        total: 1,
        eTag: 'W/"a"',
        lastModified: 'date',
        rangeStart: 0,
        rangeEnd: null,
      );
      expect(WindowsPartResume.ifRangeFor(weak), 'date');
    });

    test('no checkpoint when the server offers no ranges', () {
      expect(
        WindowsPartResume.checkpointFor(
          statusCode: 200,
          headers: {'content-length': '10'},
          rangeStart: 0,
          rangeEnd: null,
        ),
        isNull,
      );
    });

    test('a partial without validators is discarded, not trusted', () async {
      final part = File('${dir.path}${Platform.pathSeparator}x.mp4.dlpart');
      await part.writeAsBytes([1, 2, 3]);
      expect(await WindowsPartResume.readResumable(part.path), isNull);
      expect(part.existsSync(), isFalse);
    });

    test('chunk names are stable and old layouts are cleaned', () async {
      final name = WindowsPartResume.chunkFilename('download_ab:c', 0, 99);
      expect(name, WindowsPartResume.chunkFilename('download_ab:c', 0, 99));
      expect(name.contains(':'), isFalse);
      final keep = WindowsPartResume.chunkFilename('download_ab:c', 0, 49);
      final stale = WindowsPartResume.chunkFilename('download_ab:c', 0, 99);
      final other = WindowsPartResume.chunkFilename('download_other', 0, 99);
      for (final n in [
        '$keep.dlpart',
        '$stale.dlpart',
        '$stale.dlpart.json',
        other,
      ]) {
        await File('${dir.path}${Platform.pathSeparator}$n').writeAsString('x');
      }
      final removed = await WindowsPartResume.removeChunkLeftovers(
        dir.path,
        'download_ab:c',
        keep: {keep},
      );
      expect(removed, 2);
      final left = dir.listSync().map((e) => e.uri.pathSegments.last).toSet();
      expect(left, containsAll({'$keep.dlpart', other}));
    });
  });
}
