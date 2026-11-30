// Windows: sources whose site cannot be reached are asked last by Auto
// Resolve for a while, instead of costing their whole connect timeout first.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:watch_app/core/models/media_item.dart';
import 'package:watch_app/core/models/provider_info.dart';
import 'package:watch_app/core/repository/source_repository.dart';
import 'package:watch_app/core/zmode/match_store.dart';
import 'package:watch_app/core/zmode/source_matcher.dart';
import 'package:watch_app/core/zmode/source_reachability.dart';
import 'package:watch_app/core/zmode/zmode_ids.dart';
import 'package:watch_app/core/zmode/zmode_source_prefs.dart';

/// The error text a dead site produced in the tester's log.
const _connectTimeout =
    'JsRuntimeException: DioException [connection timeout]: The request '
    'connection took longer than 0:00:08.000000 and it was aborted.';

/// One search result for [title] on [src].
MediaItem _hit(String src, String title) => MediaItem(
  id: title.toLowerCase(),
  title: title,
  url: 'https://$src/$title',
  type: ProviderType.anime,
  sourceId: src,
);

/// A source repository where [dead] sources throw a connection timeout and
/// every other source answers with [bySource].
class _Sources implements SourceRepository {
  _Sources(this.bySource, {this.dead = const {}});

  final Map<String, List<MediaItem>> bySource;
  Set<String> dead;
  final searched = <String>[];

  @override
  Future<bool> ensureSourceLoaded(String sourceId) async => true;

  @override
  bool hasSource(String sourceId) =>
      bySource.containsKey(sourceId) || dead.contains(sourceId);

  @override
  Future<List<MediaItem>> search(
    String query, {
    String category = 'sub',
    String? sourceId,
  }) async {
    searched.add(sourceId!);
    if (dead.contains(sourceId)) throw Exception(_connectTimeout);
    return bySource[sourceId] ?? const [];
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// Runs the current test as the Windows desktop app.
void _onWindows() {
  debugDefaultTargetPlatformOverride = TargetPlatform.windows;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
}

void main() {
  group('SourceReachability', () {
    test('only connection-level failures count as unreachable', () {
      expect(SourceReachability.isUnreachableError(_connectTimeout), isTrue);
      expect(
        SourceReachability.isUnreachableError(
          const SocketException('Failed host lookup: anikage.cc'),
        ),
        isTrue,
      );
      expect(
        SourceReachability.isUnreachableError(
          'DioException [connection error]: Connection refused',
        ),
        isTrue,
      );
      // A slow answer means the site is alive.
      expect(
        SourceReachability.isUnreachableError(
          'DioException [receive timeout]: took longer than 0:00:15',
        ),
        isFalse,
      );
      expect(SourceReachability.isUnreachableError(StateError('dead')), isFalse);
      expect(
        SourceReachability.isUnreachableError('HTTP 404 Not Found'),
        isFalse,
      );
    });

    test('backs off 5, 10, 20 then caps at 30 minutes', () {
      expect(SourceReachability.cooldownFor(1), const Duration(minutes: 5));
      expect(SourceReachability.cooldownFor(2), const Duration(minutes: 10));
      expect(SourceReachability.cooldownFor(3), const Duration(minutes: 20));
      expect(SourceReachability.cooldownFor(4), const Duration(minutes: 30));
      expect(SourceReachability.cooldownFor(40), const Duration(minutes: 30));
    });

    test('a mark expires, grows on repeat failures and clears on success',
        () {
      var now = DateTime(2026, 11, 30, 11, 17);
      final r = SourceReachability(now: () => now, persist: false);
      r.markUnreachable('anikage');
      expect(r.isMarked('anikage'), isTrue);
      now = now.add(const Duration(minutes: 6));
      expect(r.isMarked('anikage'), isFalse, reason: 'retried after 5m');
      r.markUnreachable('anikage');
      expect(r.markOf('anikage')!.strikes, 2);
      now = now.add(const Duration(minutes: 9));
      expect(r.isMarked('anikage'), isTrue, reason: 'second mark is 10m');
      r.markReachable('anikage');
      expect(r.isMarked('anikage'), isFalse);
      expect(r.markOf('anikage'), isNull);
    });

    test('a failure long after the last one starts the backoff over', () {
      var now = DateTime(2026, 11, 30, 9);
      final r = SourceReachability(now: () => now, persist: false);
      r.markUnreachable('animegg');
      r.markUnreachable('animegg');
      now = now.add(const Duration(hours: 2));
      r.markUnreachable('animegg');
      expect(r.markOf('animegg')!.strikes, 1);
    });

    test('marked items move to the end, both halves keep their order', () {
      final r = SourceReachability(persist: false)
        ..markUnreachable('b')
        ..markUnreachable('d');
      final list = ['a', 'b', 'c', 'd', 'e'];
      expect(r.deprioritize(list, (s) => s), ['a', 'c', 'e', 'b', 'd']);
      expect(r.deprioritize(list, (s) => s, keep: {'b'}), [
        'a',
        'b',
        'c',
        'e',
        'd',
      ]);
      final clean = ['x', 'y'];
      expect(identical(r.deprioritize(clean, (s) => s), clean), isTrue);
    });

    test('marks survive a restart through the saved box', () async {
      final dir = await Directory.systemTemp.createTemp('reach');
      Hive.init(dir.path);
      addTearDown(() async {
        await Hive.close();
        await dir.delete(recursive: true);
      });
      final first = SourceReachability();
      await first.ensureLoaded();
      first.markUnreachable('anikage');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await Hive.close();

      final second = SourceReachability();
      await second.ensureLoaded();
      expect(second.isMarked('anikage'), isTrue);
      expect(second.isMarked('anikoto'), isFalse);
    });
  });

  group('Auto Resolve sweep', () {
    late Directory dir;
    late MatchStore store;
    late ZSourcePrefs prefs;
    const solo = ZCanonical(ZKind.anime, 'mal:52299');
    final list = [
      (id: 'anikage', name: 'AniKage'),
      (id: 'anikoto', name: 'AniKoto'),
      (id: 'animegg', name: 'AnimeGG'),
    ];

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('reach-matcher');
      Hive.init(dir.path);
      store = await MatchStore.open();
      prefs = await ZSourcePrefs.open();
    });
    tearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });

    SourceMatcher matcher(_Sources repo, SourceReachability reach) =>
        SourceMatcher(
          sources: repo,
          store: store,
          prefs: prefs,
          candidates: (_) => list,
          reachability: reach,
        );

    test('a site that timed out is asked last on the next sweep', () async {
      _onWindows();
      final reach = SourceReachability(persist: false);
      final repo = _Sources({
        'anikoto': [_hit('anikoto', 'Solo Leveling')],
      }, dead: {'anikage'});
      final m = matcher(repo, reach);

      final first = await m.resolve(solo, title: 'Solo Leveling');
      expect(first?.sourceId, 'anikoto');
      expect(repo.searched, ['anikage', 'anikoto']);
      expect(reach.isMarked('anikage'), isTrue);

      // A second title, so no saved match short-circuits the sweep.
      const other = ZCanonical(ZKind.anime, 'mal:1');
      repo.bySource['anikoto'] = [_hit('anikoto', 'Other Show')];
      repo.searched.clear();
      final second = await m.resolve(other, title: 'Other Show');
      expect(second?.sourceId, 'anikoto');
      expect(repo.searched, ['anikoto'], reason: 'the dead site was not hit');
    });

    test('a marked site is still asked when nothing else has the title',
        () async {
      _onWindows();
      final reach = SourceReachability(persist: false)
        ..markUnreachable('anikage');
      final repo = _Sources({
        'anikage': [_hit('anikage', 'Solo Leveling')],
        'anikoto': const [],
        'animegg': const [],
      });
      final m = matcher(repo, reach);
      final hit = await m.resolve(solo, title: 'Solo Leveling');
      expect(hit?.sourceId, 'anikage');
      expect(repo.searched, ['anikoto', 'animegg', 'anikage']);
      expect(reach.isMarked('anikage'), isFalse, reason: 'it answered');
    });

    test('the preferred source is never moved, even when marked', () async {
      _onWindows();
      await prefs.set(ZKind.anime, 'animegg');
      final reach = SourceReachability(persist: false)
        ..markUnreachable('animegg');
      final repo = _Sources({
        'animegg': [_hit('animegg', 'Solo Leveling')],
        'anikoto': [_hit('anikoto', 'Solo Leveling')],
      });
      final m = matcher(repo, reach);
      final hit = await m.resolve(solo, title: 'Solo Leveling');
      expect(hit?.sourceId, 'animegg');
      expect(repo.searched.first, 'animegg');
    });

    test('a hand pinned source is asked even when marked', () async {
      _onWindows();
      final reach = SourceReachability(persist: false)
        ..markUnreachable('anikage');
      final repo = _Sources({
        'anikage': [_hit('anikage', 'Solo Leveling')],
        'anikoto': [_hit('anikoto', 'Solo Leveling')],
      });
      final m = matcher(repo, reach);
      final pin = await m.pinTitleToSource(
        solo,
        'anikage',
        title: 'Solo Leveling',
      );
      expect(pin?.sourceId, 'anikage');
      expect(repo.searched, ['anikage']);
    });

    test('phone and TV keep the plain order and record nothing', () async {
      final reach = SourceReachability(persist: false);
      final repo = _Sources({
        'anikoto': [_hit('anikoto', 'Solo Leveling')],
      }, dead: {'anikage'});
      final m = matcher(repo, reach);
      await m.resolve(solo, title: 'Solo Leveling');
      expect(repo.searched.first, 'anikage');
      expect(reach.isMarked('anikage'), isFalse);
    });
  });
}
