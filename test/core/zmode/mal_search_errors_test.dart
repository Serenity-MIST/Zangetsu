// MAL search failures: Windows lets them escape so the repository can try its
// backup provider; phone and TV keep the upstream "no results" answer.

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/zmode/mal_catalogue.dart';
import 'package:watch_app/core/zmode/zmode_ids.dart';

/// Answers every request with [status] and a small JSON error body.
class _StatusAdapter implements HttpClientAdapter {
  _StatusAdapter(this.status);
  final int status;
  @override
  void close({bool force = false}) {}
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? s,
    Future<void>? f,
  ) async => ResponseBody.fromString(
    '{"error":"forbidden"}',
    status,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );
}

MalCatalogue _catalogue(int status) =>
    MalCatalogue(Dio()..httpClientAdapter = _StatusAdapter(status));

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test('off Windows a failed filtered search reads as no results', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(await _catalogue(403).searchFiltered('naruto', ZKind.anime), isEmpty);
  });

  test('on Windows a failed filtered search escapes', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    await expectLater(
      _catalogue(403).searchFiltered('naruto', ZKind.anime),
      throwsA(isA<DioException>()),
    );
  });

  test('on Windows a failed plain search escapes', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    await expectLater(
      _catalogue(403).search('naruto', ZKind.anime),
      throwsA(isA<DioException>()),
    );
  });
}
