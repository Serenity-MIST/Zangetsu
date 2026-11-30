import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:watch_app/core/download/download_record.dart';
import 'package:watch_app/core/download/subtitle_backfill.dart';
import 'package:watch_app/core/download/subtitle_selection.dart';
import 'package:watch_app/core/download/subtitle_sidecars.dart';
import 'package:watch_app/core/models/video_source.dart';
import 'package:watch_app/features/downloads/downloaded_episode_playback.dart';

/// A real WebVTT track with one cue.
const _vtt = 'WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nHello\n';

/// What an HLS merge over cue-less segments leaves: a header and nothing else.
const _headerOnly = 'WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:900000,LOCAL:00:00:00.000\n\n';

void main() {
  late Directory root;
  late String video;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('subtitle-backfill-');
    final show = Directory(p.join(root.path, 'Videos', 'Dawang_Raoming'));
    await Directory(p.join(show.path, 'Subtitles')).create(recursive: true);
    video = p.join(show.path, 'Dawang_Raoming_E7_1080p_0123456789abcdef.ts');
    await File(video).writeAsBytes(List<int>.filled(188, 0x47));
  });

  tearDown(() async {
    try {
      await root.delete(recursive: true);
    } on FileSystemException {
      // A temp folder left behind is harmless.
    }
  });

  DownloadRecord record({
    String id = 'r1',
    List<OfflineSubtitle> subtitles = const [],
    DownloadStatus status = DownloadStatus.done,
    String episodeUrl = 'https://source.test/ep7',
    String storageKey = 'k1',
  }) => DownloadRecord(
    id: id,
    sourceId: 'src',
    showId: 'show',
    showTitle: 'Dawang Raoming',
    showUrl: 'https://source.test/show',
    episodeId: 'ep7',
    episodeUrl: episodeUrl,
    episodeNumber: 7,
    episodeTitle: 'Episode 7',
    storageKey: storageKey,
    category: 'sub',
    quality: '1080p',
    status: status,
    filePath: video,
    subtitles: subtitles,
    createdAt: 0,
  );

  String sidecar(String name) =>
      p.join(p.dirname(video), 'Subtitles', '${p.basenameWithoutExtension(video)}_$name');

  group('always-save selection', () {
    List<Subtitle> pick(List<Subtitle> tracks, String pref) =>
        downloadSubtitleSaveSelection(
          tracks,
          pref,
          language: (s) => s.lang,
          label: (s) => s.label ?? '',
        );

    test('a few offered tracks are all saved, even with subtitles off', () {
      const few = [
        Subtitle(url: 'zh', lang: 'Chinese'),
        Subtitle(url: 'en', lang: 'English'),
      ];
      expect(pick(few, 'off').map((s) => s.url), ['zh', 'en']);
      expect(pick(few, '').map((s) => s.url), ['zh', 'en']);
    });

    test('many tracks keep the preferred language plus English', () {
      const many = [
        Subtitle(url: 'zh', lang: 'Chinese'),
        Subtitle(url: 'es', lang: 'Spanish'),
        Subtitle(url: 'en', lang: 'English'),
        Subtitle(url: 'id', lang: 'Indonesia'),
      ];
      expect(pick(many, 'es').map((s) => s.url), ['es', 'en']);
      expect(pick(many, 'off').map((s) => s.url), ['en']);
      expect(pick(many, 'en').map((s) => s.url), ['en']);
    });

    test('many tracks with neither language still save something', () {
      final many = [
        for (var i = 0; i < 12; i++) Subtitle(url: '$i', lang: 'Track $i'),
      ];
      expect(pick(many, 'off'), hasLength(kSubtitleFallbackLimit));
    });
  });

  group('empty subtitle detection', () {
    test('cue markers per format', () {
      expect(subtitleTextHasCues(_vtt, '.vtt'), isTrue);
      expect(subtitleTextHasCues(_headerOnly, '.vtt'), isFalse);
      expect(subtitleTextHasCues('1\n00:00:01,000 --> 00:00:02,000\nHi', '.srt'),
          isTrue);
      expect(subtitleTextHasCues('[Events]\nDialogue: 0,0:00:01.00', '.ass'),
          isTrue);
      expect(subtitleTextHasCues('[Script Info]\n', '.ass'), isFalse);
      expect(subtitleTextHasCues('<html>429</html> -->', '.vtt'), isFalse);
      expect(subtitleTextHasCues('   ', '.sub'), isFalse);
    });

    test('a header-only file does not count as subtitles', () async {
      await File(sidecar('English_1.vtt')).writeAsString(_headerOnly);
      // The offline player still lists it (it is not 0 bytes)...
      expect(playableSubtitlesFor(record()), hasLength(1));
      // ...but it shows nothing, so the backfill treats it as missing.
      expect(subtitleFileHasCues(sidecar('English_1.vtt')), isFalse);
      expect(usableSubtitlesFor(record()), isEmpty);
    });

    test('a real track beside the video counts, listed or not', () async {
      await File(sidecar('English_1.vtt')).writeAsString(_vtt);
      expect(usableSubtitlesFor(record()), hasLength(1));
      final listed = record(
        subtitles: [
          OfflineSubtitle(lang: 'English', path: sidecar('English_1.vtt')),
        ],
      );
      expect(usableSubtitlesFor(listed).single.path, sidecar('English_1.vtt'));
    });

    test('UTF-16 files are read too', () async {
      final path = sidecar('English_1.srt');
      final units = '1\n00:00:01,000 --> 00:00:02,000\nHi\n'.codeUnits;
      await File(path).writeAsBytes([
        0xFF,
        0xFE,
        for (final unit in units) ...[unit & 0xFF, unit >> 8],
      ]);
      expect(subtitleFileHasCues(path), isTrue);
    });
  });

  group('eligibility', () {
    test('only finished downloads that still know their source link', () {
      expect(subtitleBackfillEligible(record()), isTrue);
      expect(
        subtitleBackfillEligible(record(status: DownloadStatus.downloading)),
        isFalse,
      );
      // Rebuilt from a folder's metadata: no link to ask the source with.
      expect(
        subtitleBackfillEligible(record(episodeUrl: Uri.file(video).toString())),
        isFalse,
      );
      expect(subtitleBackfillEligible(record(episodeUrl: '')), isFalse);
    });
  });

  group('ledger', () {
    final start = DateTime(2026, 11, 30, 12);

    test('a source without subtitles is left alone for a day', () async {
      final ledger = SubtitleBackfillLedger();
      final rec = record();
      await ledger.note(rec, SubtitleBackfillOutcome.noneOffered, start);
      expect(ledger.due(rec, start.add(const Duration(hours: 23))), isFalse);
      expect(ledger.due(rec, start.add(const Duration(hours: 24))), isTrue);
    });

    test('failures retry sooner and back off', () async {
      final ledger = SubtitleBackfillLedger();
      final rec = record();
      await ledger.note(rec, SubtitleBackfillOutcome.failed, start);
      expect(ledger.due(rec, start.add(const Duration(minutes: 59))), isFalse);
      expect(ledger.due(rec, start.add(const Duration(hours: 1))), isTrue);
      await ledger.note(rec, SubtitleBackfillOutcome.failed, start);
      expect(ledger.due(rec, start.add(const Duration(hours: 1))), isFalse);
      expect(ledger.due(rec, start.add(const Duration(hours: 2))), isTrue);
    });

    test('a new download of the episode starts fresh', () async {
      final ledger = SubtitleBackfillLedger();
      await ledger.note(record(), SubtitleBackfillOutcome.noneOffered, start);
      expect(ledger.due(record(storageKey: 'k2'), start), isTrue);
    });

    test('a success clears the wait', () async {
      final ledger = SubtitleBackfillLedger();
      await ledger.note(record(), SubtitleBackfillOutcome.failed, start);
      await ledger.note(record(), SubtitleBackfillOutcome.saved, start);
      expect(ledger.due(record(), start), isTrue);
    });
  });

  group('sweep', () {
    late List<DownloadRecord> records;
    late List<String> asked;
    late Map<String, SubtitleBackfillOutcome> outcomes;
    late SubtitleBackfillSweep sweep;
    var now = DateTime(2026, 11, 30, 12);

    setUp(() {
      asked = [];
      outcomes = {};
      now = DateTime(2026, 11, 30, 12);
      sweep = SubtitleBackfillSweep(
        records: () => records,
        backfill: (rec) async {
          asked.add(rec.id);
          return SubtitleBackfillResult(
            outcomes[rec.id] ?? SubtitleBackfillOutcome.saved,
          );
        },
        ledger: SubtitleBackfillLedger(),
        offline: () => false,
        gap: Duration.zero,
        now: () => now,
      );
    });

    tearDown(() => sweep.dispose());

    test('episodes that already have subtitles are skipped', () async {
      await File(sidecar('English_1.vtt')).writeAsString(_vtt);
      final other = p.join(p.dirname(video), 'Dawang_Raoming_E8_1080p_fe.ts');
      await File(other).writeAsBytes([0x47]);
      records = [
        record(id: 'has'),
        record(id: 'missing').copyWith(filePath: () => other),
      ];
      expect(await sweep.run(), 1);
      expect(asked, ['missing']);
    });

    test('a source with no subtitles is remembered, not asked again', () async {
      records = [record(id: 'none')];
      outcomes['none'] = SubtitleBackfillOutcome.noneOffered;
      expect(await sweep.run(), 0);
      expect(await sweep.run(), 0);
      expect(asked, ['none']);
      now = now.add(const Duration(hours: 25));
      await sweep.run();
      expect(asked, ['none', 'none']);
    });

    test('network failures are tried again later', () async {
      records = [record(id: 'down')];
      outcomes['down'] = SubtitleBackfillOutcome.failed;
      await sweep.run();
      await sweep.run();
      expect(asked, ['down']);
      now = now.add(const Duration(hours: 1));
      outcomes['down'] = SubtitleBackfillOutcome.saved;
      expect(await sweep.run(), 1);
      expect(asked, ['down', 'down']);
    });

    test('nothing runs offline or while downloads are running', () async {
      records = [record()];
      final offline = SubtitleBackfillSweep(
        records: () => records,
        backfill: (rec) async {
          asked.add(rec.id);
          return const SubtitleBackfillResult(SubtitleBackfillOutcome.saved);
        },
        ledger: SubtitleBackfillLedger(),
        offline: () => true,
      );
      final busy = SubtitleBackfillSweep(
        records: () => records,
        backfill: (rec) async {
          asked.add(rec.id);
          return const SubtitleBackfillResult(SubtitleBackfillOutcome.saved);
        },
        ledger: SubtitleBackfillLedger(),
        offline: () => false,
        busy: () => true,
      );
      expect(await offline.run(), 0);
      expect(await busy.run(), 0);
      expect(asked, isEmpty);
      offline.dispose();
      busy.dispose();
    });
  });

  test('backfilled files become the player tracks of the running video', () {
    final tracks = offlineSubtitleTracks([
      OfflineSubtitle(
        lang: 'English',
        label: 'English',
        path: sidecar('English_1.vtt'),
        isDefault: true,
      ),
    ]);
    final playing = VideoSource(url: video, container: SourceContainer.mp4);
    final updated = playing.withSubtitles(tracks);
    expect(updated.url, video);
    expect(updated.subtitles.single.url, sidecar('English_1.vtt'));
    expect(updated.subtitles.single.lang, 'English');
  });
}
