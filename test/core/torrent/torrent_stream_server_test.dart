import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/torrent/torrent_stream_server.dart';

/// In-memory file whose bytes become readable only up to [available].
class _FakeSource implements TorrentByteSource {
  _FakeSource(this.data, {int? available})
    : available = available ?? data.length;

  final List<int> data;
  int available;
  final List<int> asked = [];

  @override
  int get length => data.length;

  @override
  String get contentType => 'video/x-matroska';

  @override
  Future<void> ensureAvailable(
    int start,
    int endInclusive, {
    required bool Function() isCancelled,
  }) async {
    asked.add(start);
    while (endInclusive >= available) {
      if (isCancelled()) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  @override
  Future<List<int>> read(int offset, int count) async =>
      data.sublist(offset, offset + count);
}

Future<(int, HttpHeaders, List<int>)> _get(
  String url, {
  String? range,
  String method = 'GET',
}) async {
  final client = HttpClient();
  try {
    final req = await client.openUrl(method, Uri.parse(url));
    if (range != null) req.headers.set(HttpHeaders.rangeHeader, range);
    final res = await req.close();
    final body = <int>[];
    await for (final c in res) {
      body.addAll(c);
    }
    return (res.statusCode, res.headers, body);
  } finally {
    client.close(force: true);
  }
}

void main() {
  group('parseByteRange', () {
    test('no header or another unit means the whole file', () {
      expect(parseByteRange(null, 100), isNull);
      expect(parseByteRange('items=0-1', 100), isNull);
    });

    test('closed, open and suffix ranges', () {
      expect(parseByteRange('bytes=10-19', 100), (start: 10, end: 19));
      expect(parseByteRange('bytes=90-', 100), (start: 90, end: 99));
      expect(parseByteRange('bytes=90-500', 100), (start: 90, end: 99));
      expect(parseByteRange('bytes=-30', 100), (start: 70, end: 99));
      expect(parseByteRange('bytes=-300', 100), (start: 0, end: 99));
      expect(parseByteRange('bytes=0-0,5-6', 100), (start: 0, end: 0));
    });

    test('a range past the end is unsatisfiable', () {
      expect(() => parseByteRange('bytes=100-', 100), throwsRangeError);
      expect(() => parseByteRange('bytes=20-10', 100), throwsRangeError);
    });
  });

  group('TorrentStreamServer', () {
    final data = List<int>.generate(600 * 1024, (i) => i % 251);
    late _FakeSource source;
    late TorrentStreamServer server;

    setUp(() async {
      source = _FakeSource(data);
      server = await TorrentStreamServer.start(source);
    });
    tearDown(() => server.close());

    test('serves only on loopback, at /stream', () {
      expect(server.url, startsWith('http://127.0.0.1:'));
      expect(server.url, endsWith('/stream'));
    });

    test('whole file with Accept-Ranges', () async {
      final (status, headers, body) = await _get(server.url);
      expect(status, 200);
      expect(headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
      expect(headers.contentType?.mimeType, 'video/x-matroska');
      expect(body, data);
    });

    test('a range answers 206 with Content-Range', () async {
      final (status, headers, body) = await _get(
        server.url,
        range: 'bytes=1000-1999',
      );
      expect(status, 206);
      expect(
        headers.value(HttpHeaders.contentRangeHeader),
        'bytes 1000-1999/${data.length}',
      );
      expect(body, data.sublist(1000, 2000));
    });

    test('a bad range answers 416, HEAD sends no body', () async {
      final (bad, badHeaders, _) = await _get(
        server.url,
        range: 'bytes=${data.length}-',
      );
      expect(bad, 416);
      expect(
        badHeaders.value(HttpHeaders.contentRangeHeader),
        'bytes */${data.length}',
      );
      final (head, headHeaders, body) = await _get(server.url, method: 'HEAD');
      expect(head, 200);
      expect(headHeaders.contentLength, data.length);
      expect(body, isEmpty);
    });

    test('other paths are not found', () async {
      final (status, _, _) = await _get(server.url.replaceAll('/stream', '/x'));
      expect(status, 404);
    });

    test('waits for bytes still downloading, then sends them', () async {
      source.available = 1000;
      final pending = _get(server.url, range: 'bytes=0-299999');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      source.available = data.length;
      final (status, _, body) = await pending;
      expect(status, 206);
      expect(body, data.sublist(0, 300000));
      expect(source.asked.first, 0);
    });

    test('a HEAD or 404 while a GET waits does not end that GET', () async {
      source.available = 1000;
      final pending = _get(server.url, range: 'bytes=0-299999');
      while (source.asked.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final (head, _, _) = await _get(server.url, method: 'HEAD');
      expect(head, 200);
      final (missing, _, _) = await _get(
        server.url.replaceAll('/stream', '/x'),
      );
      expect(missing, 404);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      source.available = data.length;
      final (status, _, body) = await pending;
      expect(status, 206);
      expect(body, data.sublist(0, 300000));
    });

    test('a parallel GET does not end a GET whose bytes are ready', () async {
      final results = await Future.wait([
        _get(server.url),
        _get(server.url, range: 'bytes=500000-'),
      ]);
      expect(results[0].$1, 200);
      expect(results[0].$3, data);
      expect(results[1].$1, 206);
      expect(results[1].$3, data.sublist(500000));
    });

    test('a newer GET replaces an older one still waiting', () async {
      source.available = 1000;
      // Headers only go out with the first bytes, so the old request is
      // left running and its outcome read at the end.
      final old = _get(
        server.url,
        range: 'bytes=0-299999',
      ).then((r) => r.$3.length, onError: (Object _) => -1);
      // Wait until the old request is waiting for its bytes.
      while (source.asked.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final (status, _, body) = await _get(server.url, range: 'bytes=0-99');
      expect(status, 206);
      expect(body, data.sublist(0, 100));
      // Let the old one see it was replaced (the fake polls every 10 ms);
      // it gave up without its bytes, even though they arrive now.
      await Future<void>.delayed(const Duration(milliseconds: 60));
      source.available = data.length;
      expect(await old, lessThan(300000));
    });
  });
}
