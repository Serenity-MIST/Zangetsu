import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/models/video_source.dart';
import 'package:watch_app/features/player/tv_native_player.dart';

void main() {
  test('repeated labels get a number, unique ones stay plain', () {
    expect(
      TvNativePlayer.numberRepeatedLabels(['A · Dub', 'B', 'A · Dub', 'A · Dub']),
      ['A · Dub', 'B', 'A · Dub 2', 'A · Dub 3'],
    );
  });

  test('a name that says DUB is not given a Sub tag', () {
    const src = VideoSource(
      url: 'https://x/a.m3u8',
      label: 'AniStream [YUKI] [DUB]',
      kind: AudioKind.sub,
    );
    expect(TvNativePlayer.serverLabel(src, 0), 'AniStream [YUKI] [DUB]');
  });
}
