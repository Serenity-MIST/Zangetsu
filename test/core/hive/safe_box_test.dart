import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:watch_app/core/hive/safe_box.dart';

/// A stand-in for a type an OLD build persisted via a registered adapter
/// (typeId 116). The current build no longer registers it — so reopening a box
/// that still holds one reproduces the tester's crash:
/// `HiveError: Cannot read, unknown typeId`.
class _Legacy {}

class _Id116Adapter extends TypeAdapter<_Legacy> {
  @override
  final int typeId = 116;
  @override
  _Legacy read(BinaryReader reader) => _Legacy();
  @override
  void write(BinaryWriter writer, _Legacy obj) {}
}

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('safe_box_test');
    Hive.init(dir.path);
    hiveBoxDir = dir.path; // the app sets this in initHiveForApp
    quarantinedBoxes.clear();
  });

  tearDown(() async {
    await Hive.deleteFromDisk();
    // Only this disposable fixture is removed. Windows scanners can briefly
    // retain a handle after Hive closes;retry sharing violations within1.3s.
    for (var attempt=0; attempt<6; attempt++) {
      try {
        await dir.delete(recursive:true);
        break;
      } on PathNotFoundException {
        if (await dir.exists()) rethrow;
        break;
      } on FileSystemException catch (error) {
        if (attempt==5 || ![32,33].contains(error.osError?.errorCode)) rethrow;
        await Future<void>.delayed(Duration(milliseconds:40*(1<<attempt)));
      }
    }
  });

  /// Seeds a box on disk with a value only the typeId-116 adapter can read,
  /// then forgets the adapter — leaving the exact corruption the tester hit.
  Future<void> writeUnreadableBox(String name) async {
    if (!Hive.isAdapterRegistered(116)) Hive.registerAdapter(_Id116Adapter());
    final box = await Hive.openBox(name);
    await box.put('k', _Legacy());
    await box.close();
    Hive.resetAdapters(); // current build no longer knows typeId 116
  }

  /// A failed Hive.openBox leaves an orphan errored completer, surfacing as an
  /// unhandled async error — harmless in the app (the top-level zone logs it;
  /// it's a separate future, so it can't fail init or hang the splash), but it
  /// would fail the test. Run the helper in a guarded zone that swallows that
  /// stray error, and resolve the result through our own completer so the test
  /// sees the recovered box, not the orphan.
  Future<Box<dynamic>> openIgnoringOrphanError(String name) {
    final opened = Completer<Box<dynamic>>();
    runZonedGuarded(() async {
      try {
        opened.complete(await openBoxSafely(name));
      } catch (e, s) {
        opened.completeError(e, s); // real failure → surface it, don't time out
      }
    }, (_, _) {}); // swallow ONLY Hive's orphan unhandled error
    return opened.future.timeout(const Duration(seconds: 10));
  }

  test('heals a corrupt box: opens it empty instead of throwing', () async {
    await writeUnreadableBox('legacy');
    final box = await openIgnoringOrphanError('legacy');

    expect(box.isOpen, isTrue);
    expect(box.isEmpty, isTrue); // corrupt data dropped, app still boots
  });

  test('keeps the unreadable bytes instead of deleting them', () async {
    await writeUnreadableBox('legacy');
    final before = File('${dir.path}/legacy.hive').lengthSync();
    expect(before, greaterThan(0));

    await openIgnoringOrphanError('legacy');

    // The whole point: a user's My List is recoverable, not gone.
    final kept = File('${dir.path}/legacy.hive.corrupt');
    expect(kept.existsSync(), isTrue);
    expect(kept.lengthSync(), before);
    expect(quarantinedBoxes, contains('legacy'));
  });

  test('preserves earlier recovery copies on repeated corruption', () async {
    await writeUnreadableBox('legacy');
    await openIgnoringOrphanError('legacy');
    await Hive.box('legacy').close();
    final firstBackup=File('${dir.path}/legacy.hive.corrupt');
    final retained=[...await firstBackup.readAsBytes(),42];
    await firstBackup.writeAsBytes(retained);

    await writeUnreadableBox('legacy'); // breaks again
    await openIgnoringOrphanError('legacy');

    final kept = dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.contains('.hive.corrupt'))
        .toList();
    expect(kept, hasLength(2));
    expect(await firstBackup.readAsBytes(),retained);
    expect(kept.every((file) => file.lengthSync() > 0),isTrue);
  });

  test('preserves data when the recovery directory is unavailable', () async {
    await writeUnreadableBox('legacy');
    hiveBoxDir = null; // e.g. a platform where initHiveForApp never ran

    await expectLater(openIgnoringOrphanError('legacy'), throwsStateError);
    expect(File('${dir.path}/legacy.hive').lengthSync(), greaterThan(0));
    expect(File('${dir.path}/legacy.hive.corrupt').existsSync(), isFalse);
  });

  test('incompatible live box type never triggers quarantine', () async {
    final original=await Hive.openBox<int>('live');
    await original.put('n',42);
    final before=await File('${dir.path}/live.hive').readAsBytes();
    await expectLater(openBoxSafely<String>('live'),throwsA(isA<HiveError>()));
    expect(original.get('n'),42);
    expect(await File('${dir.path}/live.hive').readAsBytes(),before);
    expect(quarantinedBoxes,isEmpty);
  });

  test('leaves a healthy box (and its data) untouched', () async {
    final box = await openBoxSafely<int>('good');
    await box.put('n', 42);
    await box.close();
    final reopened = await openBoxSafely<int>('good');
    expect(reopened.get('n'), 42);
    expect(quarantinedBoxes, isEmpty);
    expect(File('${dir.path}/good.hive.corrupt').existsSync(), isFalse);
  });
}
