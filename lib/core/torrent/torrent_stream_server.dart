import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

/// Bytes of one file that a torrent is still downloading.
///
/// [TorrentStreamServer] reads through this: it asks for a range to be ready
/// (which also tells the engine where the player is) and then reads it.
abstract class TorrentByteSource {
  /// Size of the file in bytes.
  int get length;

  /// MIME type sent to the player.
  String get contentType;

  /// Completes once bytes [start] to [endInclusive] can be read. Throws when
  /// the stream was stopped, or [isCancelled] turns true while waiting (the
  /// player gave up on this request, for example after a seek).
  Future<void> ensureAvailable(
    int start,
    int endInclusive, {
    required bool Function() isCancelled,
  });

  /// Reads [count] bytes from [offset]; only called for a range that
  /// [ensureAvailable] said is ready.
  Future<List<int>> read(int offset, int count);
}

/// A byte range a request asked for, both ends included.
typedef ByteRange = ({int start, int end});

/// Parses an HTTP `Range` header against a file of [length] bytes.
///
/// Returns null when there is no usable header (the whole file is sent),
/// the range when it is satisfiable, and throws [RangeError] when it is not
/// (answered with 416). Supports `bytes=a-b`, `bytes=a-` and `bytes=-n`; for
/// a list of ranges only the first is served, as players only ask for one.
ByteRange? parseByteRange(String? header, int length) {
  if (header == null) return null;
  final h = header.trim().toLowerCase();
  if (!h.startsWith('bytes=')) return null;
  final spec = h.substring(6).split(',').first.trim();
  final dash = spec.indexOf('-');
  if (dash < 0) return null;
  final a = spec.substring(0, dash).trim();
  final b = spec.substring(dash + 1).trim();
  if (a.isEmpty) {
    final suffix = int.tryParse(b);
    if (suffix == null) return null;
    if (suffix <= 0 || length == 0) throw RangeError('unsatisfiable');
    final n = math.min(suffix, length);
    return (start: length - n, end: length - 1);
  }
  final start = int.tryParse(a);
  if (start == null) return null;
  var end = b.isEmpty ? length - 1 : int.tryParse(b);
  if (end == null) return null;
  if (start >= length || start < 0 || end < start) {
    throw RangeError('unsatisfiable');
  }
  end = math.min(end, length - 1);
  return (start: start, end: end);
}

/// A tiny HTTP server on 127.0.0.1 that hands one torrent file to mpv.
///
/// Answers GET and HEAD on [path] with `Accept-Ranges: bytes`, 206 for a
/// range, 416 for a bad one. Each response is written in chunks; before a
/// chunk is read the source is asked to make it available, so a seek moves
/// the download to where the player now reads. Only the loopback address is
/// bound, so nothing on the network can reach it.
class TorrentStreamServer {
  TorrentStreamServer._(this._server, this._source);

  /// Path the file is served on.
  static const String path = '/stream';

  /// Bytes sent per write; also the size asked of the source at once.
  static const int chunkSize = 256 * 1024;

  final HttpServer _server;
  final TorrentByteSource _source;
  bool _closed = false;

  // Serial of the newest GET on [path]. mpv drops the old connection on a
  // seek, so an older GET that is still waiting for its bytes is given up
  // instead of holding the download at the old spot. HEAD, 404 and 416
  // answers never bump it, and a GET that already has its bytes keeps
  // streaming: a parallel probe connection cannot end the main stream.
  int _latest = 0;

  /// Starts serving [source] on a free loopback port.
  static Future<TorrentStreamServer> start(TorrentByteSource source) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final s = TorrentStreamServer._(server, source);
    server.listen(s._handle, onError: (Object _) {});
    return s;
  }

  /// The url mpv opens.
  String get url => 'http://127.0.0.1:${_server.port}$path';

  /// Stops serving; open responses end at their next chunk.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _server.close(force: true);
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    var serial = -1;
    var gone = false;
    unawaited(
      response.done.then((_) => gone = true, onError: (_) => gone = true),
    );
    bool cancelled() => gone || _closed;
    // Asked by the source only while it waits for missing bytes; remembers
    // that this request gave up so the loop below stops too.
    var gaveUp = false;
    bool superseded() {
      if (cancelled() || serial != _latest) gaveUp = true;
      return gaveUp;
    }

    try {
      if (request.uri.path != path ||
          (request.method != 'GET' && request.method != 'HEAD')) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }
      final length = _source.length;
      ByteRange? range;
      try {
        range = parseByteRange(request.headers.value('range'), length);
      } on RangeError {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
        await response.close();
        return;
      }
      final start = range?.start ?? 0;
      final end = range?.end ?? length - 1;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentTypeHeader, _source.contentType);
      response.contentLength = math.max(0, end - start + 1);
      if (range != null) {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$length',
        );
      }
      if (request.method == 'HEAD' || length == 0) {
        await response.close();
        return;
      }
      serial = ++_latest;
      var pos = start;
      while (pos <= end && !cancelled()) {
        final chunkEnd = math.min(end, pos + chunkSize - 1);
        await _source.ensureAvailable(pos, chunkEnd, isCancelled: superseded);
        // Only a request that was still waiting gives way to a newer one.
        if (gaveUp || cancelled()) break;
        final bytes = await _source.read(pos, chunkEnd - pos + 1);
        if (bytes.isEmpty) break;
        response.add(bytes);
        await response.flush();
        pos += bytes.length;
      }
      await response.close();
    } catch (_) {
      // The player hung up, or the stream stopped: drop this connection.
      try {
        await response.close();
      } catch (_) {}
    }
  }
}
