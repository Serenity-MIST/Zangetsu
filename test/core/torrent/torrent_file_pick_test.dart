import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/torrent/torrent_file_pick.dart';

void main() {
  final files = [
    (name: 'Show/readme.txt', length: 10),
    (name: 'Show/ep1.mkv', length: 500),
    (name: 'Show/sample.mp4', length: 50),
    (name: 'Show/ep2.MKV', length: 900),
  ];

  test('largest video wins when no index is given', () {
    expect(pickTorrentVideoFile(files), 3);
  });

  test('a requested video index is kept, including zero', () {
    expect(pickTorrentVideoFile(files, requestedIndex: 2), 2);
    expect(
      pickTorrentVideoFile([(name: 'a.mp4', length: 1)], requestedIndex: 0),
      0,
    );
  });

  test('bad requests and video-less torrents throw like Android', () {
    expect(
      () => pickTorrentVideoFile(files, requestedIndex: 9),
      throwsA(
        isA<TorrentFilePickError>().having(
          (e) => e.code,
          'code',
          'bad_file_index',
        ),
      ),
    );
    expect(
      () => pickTorrentVideoFile(files, requestedIndex: 0),
      throwsA(
        isA<TorrentFilePickError>().having(
          (e) => e.code,
          'code',
          'not_a_video_file',
        ),
      ),
    );
    expect(
      () => pickTorrentVideoFile([(name: 'x.nfo', length: 5)]),
      throwsA(
        isA<TorrentFilePickError>().having(
          (e) => e.code,
          'code',
          'no_video_in_torrent',
        ),
      ),
    );
  });

  test('content types follow the file ending', () {
    expect(torrentVideoContentType('a.mkv'), 'video/x-matroska');
    expect(torrentVideoContentType('a.MP4'), 'video/mp4');
    expect(torrentVideoContentType('a.bin'), 'application/octet-stream');
  });
}
