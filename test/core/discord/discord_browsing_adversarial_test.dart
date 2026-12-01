import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:watch_app/core/discord/discord_rpc.dart';
import 'package:watch_app/core/privacy/incognito_mode.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('zangetsu/discord_presence');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  late Directory directory;
  late DiscordRpc rpc;
  late Dio dio;

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 450));

  List<Map> activities() => calls
      .where((call) => call.method == 'update')
      .map((call) => (call.arguments as Map)['activity'] as Map)
      .toList();

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('discord_adversarial');
    Hive.init(directory.path);
    await Hive.openBox(DiscordRpc.boxName);
    dio = Dio();
    rpc = DiscordRpc(dio);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
  });

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    IncognitoMode.notifier.value = false;
    await Hive.box(DiscordRpc.boxName).putAll({
      'presenceStatus': 'online',
      'accessToken': 'fake-test-token',
      'expiresAt': DateTime.now()
          .add(const Duration(hours: 1))
          .millisecondsSinceEpoch,
      'browsingTitle': true,
      'largeImage': 'poster',
      'showPaused': true,
    });
    await rpc.getValidAccessToken();
    await rpc.setEnabled(true);
    await Future<void>.delayed(Duration.zero);
    calls.clear();
  });

  tearDown(() async {
    await rpc.setEnabled(false);
    await settle();
    calls.clear();
    IncognitoMode.notifier.value = false;
    debugDefaultTargetPlatformOverride = null;
  });

  tearDownAll(() async {
    messenger.setMockMethodCallHandler(channel, null);
    dio.close();
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test(
    'invalid statuses are rejected and legacy invalid values use Online',
    () async {
      await Hive.box(DiscordRpc.boxName).put('presenceStatus', 'invalid');
      expect(rpc.presenceStatus, 'online');
      await expectLater(
        rpc.setPresencePref('presenceStatus', 'invalid'),
        throwsArgumentError,
      );
    },
  );

  test(
    'disabled Rich Presence saves status without sending or reconnecting',
    () async {
      await rpc.setEnabled(false);
      await settle();
      calls.clear();
      await rpc.setPresencePref('presenceStatus', 'invisible');
      await settle();
      expect(rpc.presenceStatus, 'invisible');
      expect(calls, isEmpty);
    },
  );

  test('clear cannot be undone by unfinished browsing work', () async {
    final pending = rpc.setBrowsing(title: 'Already left');
    rpc.clear();
    await pending;
    await settle();
    expect(activities(), isEmpty);
  });

  test('clear cannot be undone by unfinished watching work', () async {
    final pending = rpc.setWatching(title: 'Already stopped');
    rpc.clear();
    await pending;
    await settle();
    expect(activities(), isEmpty);
  });

  test('scheduled exit clear discards older unfinished browsing', () async {
    final pending = rpc.setBrowsing(title: 'Already left');
    rpc.clear(delay: const Duration(milliseconds: 50));
    await pending;
    await settle();
    expect(activities(), isEmpty);
  });

  test('disabled and incognito browsing never publish', () async {
    IncognitoMode.notifier.value = true;
    await rpc.setBrowsing(title: 'Hidden');
    await settle();
    expect(activities(), isEmpty);
    IncognitoMode.notifier.value = false;
    await rpc.setEnabled(false);
    await settle();
    calls.clear();
    await rpc.setBrowsing(title: 'Disabled');
    await settle();
    expect(activities(), isEmpty);
  });

  test('disable during browsing does not replay it when re-enabled', () async {
    final pending = rpc.setBrowsing(title: 'Before disable');
    await rpc.setEnabled(false);
    await pending;
    await settle();
    calls.clear();
    await rpc.setEnabled(true);
    await settle();
    expect(activities(), isEmpty);
  });

  test('native-player lifecycle pause keeps watching activity', () async {
    await rpc.setWatching(title: 'Still playing');
    await settle();
    calls.clear();
    rpc.onPaused();
    await settle();
    expect(
      calls.where((call) => call.method == 'clear' || call.method == 'close'),
      isEmpty,
    );
  });
}
