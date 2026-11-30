import 'dart:convert';
import 'dart:io';

import 'package:dtorrent_task_v2/dtorrent_task_v2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/torrent/desktop_torrent_service.dart';
import 'package:watch_app/core/torrent/torrent_service.dart';

/// Bencodes the few value kinds an info dictionary needs.
List<int> _bencode(Object value) {
  if (value is int) return ascii.encode('i${value}e');
  if (value is String) return _bencode(utf8.encode(value));
  if (value is List<int>) {
    return [...ascii.encode('${value.length}:'), ...value];
  }
  if (value is Map<String, Object>) {
    final keys = value.keys.toList()..sort();
    return [
      ...ascii.encode('d'),
      for (final k in keys) ...[..._bencode(k), ..._bencode(value[k]!)],
      ...ascii.encode('e'),
    ];
  }
  throw ArgumentError(value);
}

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test('a magnet info dictionary parses as a whole torrent', () {
    final info = _bencode(<String, Object>{
      'name': 'Episode 01.mkv',
      'length': 3 * 16384,
      'piece length': 16384,
      'pieces': Uint8List(3 * 20),
    });
    final model = TorrentParser.parseBytes(wrapInfoDictionary(info));
    expect(model.name, 'Episode 01.mkv');
    expect(model.files.single.length, 3 * 16384);
    expect(model.pieceLength, 16384);
    expect(model.infoHash, hasLength(40));
  });

  test('a link that is neither magnet nor http fails cleanly', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final service = DesktopTorrentService(workRoot: dir);
    await expectLater(
      service.startStream('ftp://x.test/a.torrent'),
      throwsA(
        isA<TorrentStreamException>().having((e) => e.code, 'code', 'bad_link'),
      ),
    );
    await expectLater(
      service.startStream('magnet:?dn=no-hash'),
      throwsA(
        isA<TorrentStreamException>().having((e) => e.code, 'code', 'bad_link'),
      ),
    );
    // Nothing is running, so a stop completes at once.
    await service.stop('');
  });

  test('the platform service is the desktop engine only on Windows', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(createPlatformTorrentService(), isA<DesktopTorrentService>());
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final phone = createPlatformTorrentService();
    expect(phone, isA<TorrentService>());
    expect(phone, isNot(isA<DesktopTorrentService>()));
  });
}
