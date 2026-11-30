import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:watch_app/core/playback/tv_track_helpers.dart';
import 'package:watch_app/core/theme/app_font_prefs.dart';
import 'package:watch_app/core/theme/app_text.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('app_font_prefs');
    Hive.init(dir.path);
    AppText.fontFamily = AppText.defaultFontFamily;
    await AppFontPrefs.init();
  });

  tearDown(() async {
    await Hive.close();
    await dir.delete(recursive: true);
  });

  test('a fresh install is on the default', () {
    expect(AppText.defaultFontFamily, AppFontPrefs.systemFamily);
    expect(AppFontPrefs.family, AppFontPrefs.systemFamily);
    expect(AppText.fontFamily, AppFontPrefs.systemFamily);
    expect(AppText.body.fontFamily, isNull);
  });

  test('choosing a font applies it and bumps the revision', () async {
    final before = AppFontPrefs.revision.value;
    await AppFontPrefs.setFamily('Rubik');
    expect(AppFontPrefs.family, 'Rubik');
    // The styles have to follow — they are getters for exactly this reason.
    expect(AppText.fontFamily, 'Rubik');
    expect(AppText.body.fontFamily, 'Rubik');
    expect(AppText.largeTitle.fontFamily, 'Rubik');
    // main.dart rebuilds MaterialApp off this.
    expect(AppFontPrefs.revision.value, greaterThan(before));
  });

  test('a bundled choice survives a restart', () async {
    await AppFontPrefs.setFamily('Inter');
    AppText.fontFamily = 'something else entirely';
    await AppFontPrefs.init(); // as boot does
    expect(AppText.fontFamily, 'Inter');
  });

  test('a downloaded choice that cannot be re-fetched falls back', () async {
    // FontLoader registrations do not survive a restart, so boot re-fetches.
    // With no network (as here) the font is not on the device — applying it
    // anyway would draw the platform default and look like a broken setting,
    // so boot must fall back to the default instead.
    await AppFontPrefs.setFamily('Montserrat');
    AppText.fontFamily = 'something else entirely';
    await AppFontPrefs.init();
    expect(AppText.fontFamily, AppText.defaultFontFamily);
    // The CHOICE is kept though — it comes back once the download succeeds.
    expect(AppFontPrefs.family, 'Montserrat');
  });

  test(
    'a font that is no longer offered falls back, it does not stick',
    () async {
      // A family dropped from the list would otherwise leave the app asking for
      // one that pubspec never declares — which renders as the platform default
      // and reads as a bug rather than a choice.
      await Hive.box(AppFontPrefs.boxName).put('family', 'Comic Sans MS');
      expect(AppFontPrefs.family, AppText.defaultFontFamily);
    },
  );

  test('a bundled font really is in the APK', () async {
    // pubspec is the contract for these: claiming bundled without declaring it
    // means no download is attempted AND Flutter has no such family, so it
    // silently draws the platform default.
    final pubspec = await File('pubspec.yaml').readAsString();
    for (final f in AppFontPrefs.fonts.where((f) => f.bundled)) {
      expect(
        _declaresFamily(pubspec, f.family),
        isTrue,
        reason: '"${f.family}" claims bundled but pubspec never declares it',
      );
      // Declared is not enough: a missing .ttf fails the asset bundle, so
      // every file listed under the family must really be in the repo.
      final assets = _familyAssets(pubspec, f.family);
      expect(assets, isNotEmpty, reason: '"${f.family}" lists no font file');
      for (final a in assets) {
        expect(File(a).existsSync(), isTrue, reason: '"$a" is missing');
      }
    }
  });

  test('the default is available without a font download', () async {
    expect(AppFontPrefs.isSystem(AppText.defaultFontFamily), isTrue);
    expect(await AppFontPrefs.ensure(AppText.defaultFontFamily), isTrue);
    expect(AppFontPrefs.fonts.first.family, AppText.defaultFontFamily);
  });

  test('an existing saved Nunito choice survives reopening', () async {
    await Hive.box(AppFontPrefs.boxName).put('family', 'Nunito');
    await Hive.close();
    await AppFontPrefs.init();
    expect(AppFontPrefs.family, 'Nunito');
    expect(AppText.body.fontFamily, 'Nunito');
  });

  test(
    'a downloadable font is NOT bundled, or it costs install size',
    () async {
      final pubspec = await File('pubspec.yaml').readAsString();
      // System is neither bundled nor downloaded — it is the platform font.
      final fetchable = AppFontPrefs.fonts.where(
        (f) => !f.bundled && !AppFontPrefs.isSystem(f.family),
      );
      for (final f in fetchable) {
        expect(
          _declaresFamily(pubspec, f.family),
          isFalse,
          reason: '"${f.family}" is meant to download but is in the APK',
        );
        // And the fetcher has to know the filename, or ensure() can never work.
        expect(
          subtitleFontFileName(f.family),
          isNotNull,
          reason: '"${f.family}" has no file mapping, so it can never download',
        );
      }
    },
  );

  test('no single-weight font is offered', () async {
    // Flutter fakes the bold on a single-weight file and every heading here is
    // w600 or heavier, so it looks smeared. Poppins and Lato are bundled and
    // both are single-weight — they must stay out of the picker.
    for (final f in AppFontPrefs.fonts) {
      expect(f.family, isNot('Poppins'));
      expect(f.family, isNot('Lato'));
    }
  });
}

/// Whether [pubspec] declares a `- family: [family]` entry under `fonts:`.
///
/// Matched per line rather than with a trailing `\n`, because a Windows
/// checkout (git core.autocrlf, the default on CI's windows-latest) gives the
/// file CRLF endings and a literal `\n` match would never hit.
bool _declaresFamily(String pubspec, String family) => RegExp(
  r'^\s*- family: ' + RegExp.escape(family) + r'\s*$',
  multiLine: true,
).hasMatch(pubspec);

/// The `asset:` paths pubspec lists under the `- family: [family]` entry,
/// read up to the next family; empty when the family is not declared.
List<String> _familyAssets(String pubspec, String family) {
  final lines = pubspec.split(RegExp(r'\r?\n'));
  final familyLine = RegExp(r'^\s*- family:\s*(.+?)\s*$');
  final assetLine = RegExp(r'^\s*- asset:\s*(.+?)\s*$');
  final out = <String>[];
  var inFamily = false;
  for (final line in lines) {
    final f = familyLine.firstMatch(line);
    if (f != null) {
      inFamily = f.group(1) == family;
      continue;
    }
    final a = assetLine.firstMatch(line);
    if (inFamily && a != null) out.add(a.group(1)!);
  }
  return out;
}
