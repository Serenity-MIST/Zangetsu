import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/download/download_manager.dart';
import 'package:watch_app/core/download/hls_downloader.dart';
import 'package:watch_app/core/download/subtitle_selection.dart';
import 'package:watch_app/core/models/video_source.dart';
import 'package:watch_app/core/playback/subtitle_language.dart';

class _HlsResponses implements HttpClientAdapter {
  _HlsResponses(this.master);

  /// The master playlist served at /master.m3u8.
  final String master;
  final requested = <String>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    requested.add(options.uri.path);
    final path = options.uri.path;
    final text = switch (path) {
      '/master.m3u8' => master,
      _ when path.endsWith('.m3u8') =>
        '#EXTM3U\n#EXTINF:5,\n${path.substring(1).replaceAll('.m3u8', '.vtt')}\n#EXT-X-ENDLIST',
      _ when path.endsWith('.vtt') =>
        'WEBVTT\n\n00:00:00.000 --> 00:00:04.000\nHello $path\n',
      _ => throw StateError('Unexpected subtitle request: $path'),
    };
    return ResponseBody.fromString(text, 200);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  List<Subtitle> select(List<Subtitle> tracks, String pref) =>
      downloadSubtitleSelection(
        tracks,
        pref,
        language: (track) => track.lang,
        label: (track) => track.label ?? '',
      );
  const tracks = [
    Subtitle(url: 'forced', lang: 'eng', label: 'English forced'),
    Subtitle(url: 'full', lang: 'en-US', label: 'English'),
    Subtitle(url: 'spanish', lang: 'Spanish'),
    Subtitle(url: 'duplicate', lang: 'English SDH'),
  ];
  test('one complete track, matching ISO aliases and region tags', () {
    expect(select(tracks, 'en').single.url, 'full');
    expect(select(tracks, 'es').single.url, 'spanish');
  });

  test('off saves nothing', () {
    expect(select(tracks, 'off'), isEmpty);
    expect(select(tracks, ' OFF '), isEmpty);
  });

  test('a missing preferred language falls back to English, not to none', () {
    expect(select(tracks, 'ja').single.url, 'full');
  });

  test(
    'Chinese drama tracks (CloudStream style, language only) keep English',
    () {
      // How a CloudStream drama plugin hands over subtitles: language text in
      // `lang`, no label.
      const drama = [
        Subtitle(url: 'zh', lang: 'Chinese'),
        Subtitle(url: 'zh-en', lang: 'Chinese - English'),
        Subtitle(url: 'id', lang: 'Indonesia'),
      ];
      expect(select(drama, 'en').single.url, 'zh-en');
      // Preference with no match (Arabic): English is the second choice.
      expect(select(drama, 'ar').single.url, 'zh-en');
      // Chinese viewers still get the Chinese track.
      expect(select(drama, 'zh').single.url, 'zh');
    },
  );

  test('labels and codes are matched loosely', () {
    expect(
      select(const [
        Subtitle(url: 'cc', lang: '', label: 'English [CC]'),
      ], 'en').single.url,
      'cc',
    );
    expect(
      select(const [Subtitle(url: 'eng', lang: 'ENG')], 'en').single.url,
      'eng',
    );
    expect(
      select(const [Subtitle(url: 'glued', lang: 'EngSub')], 'en').single.url,
      'glued',
    );
    // "eng" must not match inside another word.
    expect(
      select(const [
        Subtitle(url: 'bn', lang: 'Bengali'),
        Subtitle(url: 'en', lang: 'English'),
      ], 'en').single.url,
      'en',
    );
  });

  test('a language field match beats a label-only mention', () {
    expect(
      select(const [
        Subtitle(url: 'label', lang: 'zh', label: 'Chinese - English'),
        Subtitle(url: 'field', lang: 'en', label: 'Subtitles'),
      ], 'en').single.url,
      'field',
    );
  });

  test('unlabelled or unknown tracks are all kept when nothing matches', () {
    final picked = select(const [
      Subtitle(url: 'a', lang: ''),
      Subtitle(url: 'b', lang: 'Track 2'),
      Subtitle(url: 'c', lang: 'Signs', label: 'Signs & Songs'),
    ], 'en');
    // Complete tracks first, the signs-only track last.
    expect(picked.map((s) => s.url), ['a', 'b', 'c']);
  });

  test('an unknown or empty preference still saves something', () {
    expect(select(tracks, 'sv').single.url, 'full');
    expect(select(tracks, '').single.url, 'full');
    expect(select(const <Subtitle>[], 'en'), isEmpty);
  });

  test('the fallback is capped for streams listing many languages', () {
    final many = [
      for (var i = 0; i < 20; i++) Subtitle(url: '$i', lang: 'Track $i'),
    ];
    expect(select(many, 'en'), hasLength(kSubtitleFallbackLimit));
  });

  test('subtitles carried only by other links of the episode are used', () {
    const picked = VideoSource(url: 'https://cdn.test/a.mp4');
    const mirrors = [
      VideoSource(
        url: 'https://cdn.test/b.mp4',
        subtitles: [Subtitle(url: 'https://subs.test/en.vtt', lang: 'English')],
      ),
      VideoSource(
        url: 'https://cdn.test/c.mp4',
        subtitles: [
          Subtitle(url: 'https://subs.test/en.vtt', lang: 'English'),
          Subtitle(url: 'https://subs.test/zh.vtt', lang: 'Chinese'),
        ],
      ),
    ];
    expect(
      DownloadManager.subtitleOffersFor(picked, mirrors).map((s) => s.url),
      ['https://subs.test/en.vtt', 'https://subs.test/zh.vtt'],
    );
    const own = VideoSource(
      url: 'https://cdn.test/a.mp4',
      subtitles: [Subtitle(url: 'https://subs.test/own.vtt', lang: 'en')],
    );
    expect(
      DownloadManager.subtitleOffersFor(own, mirrors).single.url,
      'https://subs.test/own.vtt',
    );
  });

  test('HLS selection happens before rendition and segment requests', () async {
    final adapter = _HlsResponses(
      '#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,NAME="Spanish",LANGUAGE="es",URI="es.m3u8"\n#EXT-X-MEDIA:TYPE=SUBTITLES,NAME="English",LANGUAGE="eng",URI="en.m3u8"\n#EXT-X-MEDIA:TYPE=SUBTITLES,NAME="English SDH",LANGUAGE="en",URI="sdh.m3u8"',
    );
    final downloader = HlsDownloader(Dio()..httpClientAdapter = adapter);
    final subs = await downloader.fetchSubtitleTracks(
      'https://test.example/master.m3u8',
      {},
      preferredLanguage: 'en',
    );
    expect(subs, hasLength(1));
    expect(subs.single.vtt, contains('Hello'));
    expect(adapter.requested, ['/master.m3u8', '/en.m3u8', '/en.vtt']);
  });

  test('HLS renditions with no preferred match are still saved', () async {
    final adapter = _HlsResponses(
      '#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,NAME="Chinese",LANGUAGE="zh",URI="zh.m3u8"\n#EXT-X-MEDIA:TYPE=SUBTITLES,NAME="Malay",LANGUAGE="ms",URI="ms.m3u8"',
    );
    final downloader = HlsDownloader(Dio()..httpClientAdapter = adapter);
    final subs = await downloader.fetchSubtitleTracks(
      'https://test.example/master.m3u8',
      {},
      preferredLanguage: 'en',
    );
    expect(subs.map((s) => s.lang), ['zh', 'ms']);
  });

  test('fan-sub labels with a stem glued to "sub" match their language', () {
    const fanSubs = [
      Subtitle(url: 'viet', lang: '', label: 'Vietsub'),
      Subtitle(url: 'indo', lang: '', label: 'indosub'),
      Subtitle(url: 'eng', lang: '', label: '[EngSub] Episode 3'),
      Subtitle(url: 'thai', lang: '', label: 'ThaiSubs'),
    ];
    expect(select(fanSubs, 'vi').single.url, 'viet');
    expect(select(fanSubs, 'id').single.url, 'indo');
    expect(select(fanSubs, 'en').single.url, 'eng');
    expect(select(fanSubs, 'th').single.url, 'thai');
  });

  test('a glued stem is read from the start of the word', () {
    final vietnamese = languageByPref('vi')!;
    final indonesian = languageByPref('id')!;
    expect(subtitleTextMatches('Vietsub', vietnamese), isTrue);
    expect(subtitleTextMatches('VIETSUB HD', vietnamese), isTrue);
    expect(subtitleTextMatches('indosub', indonesian), isTrue);
    // "Vietsub" is not some other language whose code is inside the word.
    expect(subtitleTextMatches('Vietsub', languageByPref('en')!), isFalse);
  });
}
