import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/profiles/klipy_gif_service.dart';
import 'package:watch_app/core/profiles/viewer_profile.dart';
import 'package:watch_app/core/profiles/viewer_profile_avatar.dart';

/// Windows avatar sharpness: photos decode so their short side covers the
/// circle, and KLIPY avatars are drawn from the 'md' rendition while the
/// saved URL stays 'sm'. Phone keeps the original fit decode and 'sm' file.
void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  group('viewerProfileAvatarColor', () {
    test('Windows gives each icon avatar its own colour', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      expect(viewerProfileAvatarColor(1), const Color(0xFF408CFF));
      expect(viewerProfileAvatarColor(2), const Color(0xFF8D63D6));
      expect(viewerProfileAvatarColor(6), const Color(0xFF408CFF));
    });

    test('phone keeps the flat avatar fill', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(viewerProfileAvatarColor(1), viewerProfileAvatarFill);
      expect(viewerProfileAvatarColor(3), viewerProfileAvatarFill);
    });
  });

  group('avatarCoverTargetSize', () {
    test('a wide photo keeps its short side at the circle size', () {
      final size = avatarCoverTargetSize(1200, 600, 96);
      expect(size.height, 96);
      expect(size.width, 192);
    });

    test('a tall photo keeps its short side at the circle size', () {
      final size = avatarCoverTargetSize(400, 1000, 120);
      expect(size.width, 120);
      expect(size.height, 300);
    });

    test('a square photo decodes at the circle size', () {
      final size = avatarCoverTargetSize(512, 512, 96);
      expect(size.width, 96);
      expect(size.height, 96);
    });

    test('small images are never scaled up', () {
      final size = avatarCoverTargetSize(80, 60, 96);
      expect(size.width, isNull);
      expect(size.height, isNull);
    });
  });

  Widget face(String url) => MediaQuery(
    data: const MediaQueryData(devicePixelRatio: 2),
    child: Directionality(
      textDirection: TextDirection.ltr,
      child: ProfileAvatarFace(
        profile: const ViewerProfile(id: 'test', name: 'Test'),
        photoUrl: url,
        iconSize: 24,
        photoDiameter: 48,
      ),
    ),
  );

  testWidgets('Windows decodes photos to cover the circle at device pixels', (
    tester,
  ) async {
    await tester.pumpWidget(face('https://cdn.example/avatar.jpg'));

    final provider = tester.widget<Image>(find.byType(Image)).image;
    expect(provider, isA<AvatarCoverImage>());
    final cover = provider as AvatarCoverImage;
    expect(cover.size, 96);
    expect(cover.imageProvider, isA<CachedNetworkImageProvider>());
    expect(
      (cover.imageProvider as CachedNetworkImageProvider).url,
      'https://cdn.example/avatar.jpg',
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('phone keeps the original fit decode', (tester) async {
    await tester.pumpWidget(face('https://cdn.example/avatar.jpg'));

    final provider = tester.widget<Image>(find.byType(Image)).image;
    expect(provider, isA<ResizeImage>());
    expect((provider as ResizeImage).policy, ResizeImagePolicy.fit);
  });

  test('cover image keys match for the same source and size', () {
    final a = AvatarCoverImage(
      CachedNetworkImageProvider('https://cdn.example/a.gif'),
      size: 96,
    );
    final b = AvatarCoverImage(
      CachedNetworkImageProvider('https://cdn.example/a.gif'),
      size: 96,
    );
    expect(a, b);
    expect(a.hashCode, b.hashCode);
    expect(
      const AvatarCoverImageKey('k', 96),
      isNot(const AvatarCoverImageKey('k', 128)),
    );
  });

  group('KLIPY avatar size', () {
    Map<String, dynamic> item() => {
      'slug': 'zoro-wave',
      'title': 'zoro',
      'file': {
        for (final size in const ['xs', 'sm', 'md', 'hd'])
          size: {
            'gif': {'url': 'https://static.klipy.com/zoro-$size.gif'},
          },
      },
    };

    setUp(debugClearKlipyLargeAvatarUrls);

    test('Windows still saves the platform-neutral sm rendition', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final gif = KlipyGif.fromJson(item());
      expect(gif?.avatarUrl, 'https://static.klipy.com/zoro-sm.gif');
      expect(gif?.thumbnailUrl, 'https://static.klipy.com/zoro-xs.gif');
    });

    test('Windows draws a picked GIF from its md rendition', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final gif = KlipyGif.fromJson({
        ...item(),
        'file': {
          'sm': {
            'gif': {'url': 'https://static.klipy.com/ii/a1/Small.gif'},
          },
          'md': {
            'gif': {'url': 'https://static.klipy.com/ii/b2/Medium.gif'},
          },
        },
      });
      expect(gif?.avatarUrl, 'https://static.klipy.com/ii/a1/Small.gif');
      expect(
        klipyAvatarDisplayUrl(gif!.avatarUrl),
        'https://static.klipy.com/ii/b2/Medium.gif',
      );
    });

    test('Windows upgrades an existing stored sm URL to md', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      expect(
        klipyAvatarDisplayUrl('https://static.klipy.com/zoro-sm.gif'),
        'https://static.klipy.com/zoro-md.gif',
      );
      expect(
        klipyAvatarDisplayUrl('https://static.klipy.com/gifs/sm/zoro.gif'),
        'https://static.klipy.com/gifs/md/zoro.gif',
      );
    });

    test('Windows keeps URLs it cannot upgrade', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      for (final url in const [
        'https://static.klipy.com/ii/a1/smile.gif',
        'https://cdn.example/zoro-sm.gif',
      ]) {
        expect(klipyAvatarDisplayUrl(url), url);
      }
    });

    test('phone leaves a stored sm URL unchanged', () {
      KlipyGif.fromJson(item());
      expect(
        klipyAvatarDisplayUrl('https://static.klipy.com/zoro-sm.gif'),
        'https://static.klipy.com/zoro-sm.gif',
      );
    });

    testWidgets(
      'Windows avatar face loads md with the stored URL as fallback',
      (tester) async {
        await tester.pumpWidget(face('https://static.klipy.com/zoro-sm.gif'));
        final urls = tester
            .widgetList<Image>(find.byType(Image))
            .map((i) => (i.image as AvatarCoverImage).imageProvider)
            .cast<CachedNetworkImageProvider>()
            .map((p) => p.url);
        expect(urls.first, 'https://static.klipy.com/zoro-md.gif');
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );

    testWidgets('phone avatar face loads the stored sm URL', (tester) async {
      await tester.pumpWidget(face('https://static.klipy.com/zoro-sm.gif'));
      final provider =
          tester.widget<Image>(find.byType(Image)).image as ResizeImage;
      expect(
        (provider.imageProvider as CachedNetworkImageProvider).url,
        'https://static.klipy.com/zoro-sm.gif',
      );
    });
  });
}
