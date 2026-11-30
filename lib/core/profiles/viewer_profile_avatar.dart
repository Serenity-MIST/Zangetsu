import 'dart:async';
import 'dart:math' as math;
import 'dart:ui'
    show Codec, ImmutableBuffer, TargetImageSize, TargetImageSizeCallback;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../cache/app_image_cache.dart';
import '../theme/app_colors.dart';
import '../ui/image_fade.dart';
import 'klipy_gif_service.dart';
import 'profile_avatar_reference.dart';
import 'viewer_profile.dart';

const viewerProfileAvatarIcons = <IconData>[
  Icons.person_rounded,
  Icons.face_rounded,
  Icons.child_care_rounded,
  Icons.pets_rounded,
  Icons.rocket_launch_rounded,
  Icons.star_rounded,
  Icons.sports_esports_rounded,
  Icons.palette_rounded,
  Icons.music_note_rounded,
  Icons.favorite_rounded,
  Icons.movie_rounded,
  Icons.book_rounded,
];

/// Flat neutral fill behind every avatar glyph/photo. Fixed, not tied to
/// Material You tones, so the border ring always reads against it.
const viewerProfileAvatarFill = Color(0xFF23262B);

/// Per-avatar fill colours Windows uses behind the icon avatars (blue,
/// purple, green, orange, pink), picked by avatar index.
const _avatarColors = <Color>[
  Color(0xFF408CFF),
  Color(0xFF8D63D6),
  Color(0xFF2EAA87),
  Color(0xFFE58A37),
  Color(0xFFE65D7A),
];

IconData viewerProfileAvatarIcon(int avatar) =>
    viewerProfileAvatarIcons[avatar.clamp(
      0,
      viewerProfileAvatarIcons.length - 1,
    )];

/// Fill colour behind [avatar]. Windows keeps its own colour per avatar (the
/// accent for avatar 0); phone and TV use the flat [viewerProfileAvatarFill].
Color viewerProfileAvatarColor(int avatar) =>
    defaultTargetPlatform == TargetPlatform.windows
    ? (avatar == 0
          ? AppColors.accent
          : _avatarColors[(avatar - 1) % _avatarColors.length])
    : viewerProfileAvatarFill;

String viewerProfileHeroTag(String profileId) => 'viewer-profile-$profileId';

/// Use a profile's own photo first; the account photo is only the default
/// profile's fallback. A missing URL lets [ProfileAvatarFace] show its icon.
String? profilePhotoForFace({
  required ViewerProfile profile,
  required String? accountPhotoUrl,
}) {
  final profilePhoto = profile.photoUrl;
  if (profilePhoto != null && profilePhoto.isNotEmpty) return profilePhoto;
  return profile.isDefault ? accountPhotoUrl : null;
}

/// Icon or account photo. Photos are circular by default; the launch picker
/// can opt into rounded-square crops. Failed photos fall back to the icon.
class ProfileAvatarFace extends StatelessWidget {
  const ProfileAvatarFace({
    super.key,
    required this.profile,
    this.photoUrl,
    required this.iconSize,
    required this.photoDiameter,
    this.photoBorderRadius,
    this.klipyGifService,
  });

  final ViewerProfile profile;
  final String? photoUrl;
  final double iconSize;
  final double photoDiameter;
  final BorderRadius? photoBorderRadius;
  final KlipyGifService? klipyGifService;

  @override
  Widget build(BuildContext context) {
    final icon = Icon(
      viewerProfileAvatarIcon(profile.avatar),
      size: iconSize,
      color: Colors.white,
    );
    final url = photoUrl;
    if (url == null || url.isEmpty) return icon;
    if (isKlipyAvatarReference(url)) {
      final slug = klipyAvatarSlug(url);
      if (slug == null) return icon;
      return FutureBuilder<String?>(
        future: (klipyGifService ?? KlipyGifService.shared).avatarUrlForSlug(
          slug,
        ),
        builder: (context, snapshot) => snapshot.data == null
            ? icon
            : _photo(context, icon, snapshot.data!),
      );
    }
    return _photo(context, icon, url);
  }

  Widget _photo(BuildContext context, Widget icon, String url) {
    // Windows: a KLIPY GIF may have a larger file saved from an earlier run;
    // redraw once that local lookup box is open. Phone/TV draw as before.
    if (defaultTargetPlatform == TargetPlatform.windows &&
        isKlipyAvatarMediaUrl(url)) {
      unawaited(ensureKlipyAvatarSizesLoaded());
      return ValueListenableBuilder<int>(
        valueListenable: klipyAvatarSizesRevision,
        builder: (context, _, _) => _photoFrame(context, icon, url),
      );
    }
    return _photoFrame(context, icon, url);
  }

  /// The circular (or rounded) photo over the [icon], drawn from [url] (the
  /// larger KLIPY file on Windows, with [url] as the fallback).
  Widget _photoFrame(BuildContext context, Widget icon, String url) {
    final decodeSize =
        (photoDiameter * (MediaQuery.maybeOf(context)?.devicePixelRatio ?? 1))
            .round();
    // Windows draws a KLIPY GIF from its larger 'md' file (the stored URL is
    // left as is); if that file fails, fall back to the stored URL.
    final displayUrl = klipyAvatarDisplayUrl(url);
    final fallback = displayUrl == url
        ? null
        : _photoImage(url, decodeSize, null);
    final image = _photoImage(displayUrl, decodeSize, fallback);
    return SizedBox.square(
      dimension: photoDiameter,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Center(child: icon),
          if (photoBorderRadius == null)
            ClipOval(child: image)
          else
            ClipRRect(borderRadius: photoBorderRadius!, child: image),
        ],
      ),
    );
  }

  /// Decoded avatar image for [url] at [decodeSize] physical pixels. When it
  /// fails to load, shows [fallback] (or nothing, revealing the icon).
  Widget _photoImage(String url, int decodeSize, Widget? fallback) {
    final source = AppImageCache.imageProvider(url);
    // Windows: decode so the SHORT side covers the circle. The fit policy
    // below limits the LONG side instead, so a non-square photo ended up
    // smaller than the circle and was stretched back up (blurry avatars on
    // the Who's watching picker and the title bar). Phone/TV keep fit.
    final ImageProvider provider =
        defaultTargetPlatform == TargetPlatform.windows
        ? AvatarCoverImage(source, size: decodeSize)
        : ResizeImage(
            source,
            width: decodeSize,
            height: decodeSize,
            policy: ResizeImagePolicy.fit,
          );
    return Image(
      image: provider,
      fit: BoxFit.cover,
      filterQuality: FilterQuality.high,
      frameBuilder: imageFadeIn,
      errorBuilder: (_, _, _) => fallback ?? const SizedBox.shrink(),
    );
  }
}

/// Decode size that makes an image of [intrinsicWidth] x [intrinsicHeight]
/// cover a [size] x [size] square: the short side becomes [size] and the
/// aspect ratio is kept. Images already smaller than that are never scaled
/// up (null width/height keeps the intrinsic size).
@visibleForTesting
TargetImageSize avatarCoverTargetSize(
  int intrinsicWidth,
  int intrinsicHeight,
  int size,
) {
  if (intrinsicWidth <= 0 || intrinsicHeight <= 0 || size <= 0) {
    return const TargetImageSize();
  }
  final scale = math.max(size / intrinsicWidth, size / intrinsicHeight);
  if (scale >= 1) return const TargetImageSize();
  return TargetImageSize(
    width: math.max(1, (intrinsicWidth * scale).ceil()),
    height: math.max(1, (intrinsicHeight * scale).ceil()),
  );
}

/// Windows avatar image provider: decodes [imageProvider] so its short side
/// covers a [size]-pixel circle (see [avatarCoverTargetSize]), keeping the
/// memory saving of [ResizeImage] without the blur its fit policy causes
/// on non-square photos. Works for animated GIFs too.
class AvatarCoverImage extends ImageProvider<AvatarCoverImageKey> {
  /// Wraps [imageProvider], decoding it to cover [size] physical pixels.
  const AvatarCoverImage(this.imageProvider, {required this.size});

  /// The provider that loads the original bytes (normally the app cache).
  final ImageProvider imageProvider;

  /// Target diameter in physical pixels.
  final int size;

  @override
  Future<AvatarCoverImageKey> obtainKey(ImageConfiguration configuration) {
    // Stay synchronous when the wrapped provider is, like ResizeImage, so a
    // cached avatar paints on the first frame without a flash.
    Completer<AvatarCoverImageKey>? completer;
    SynchronousFuture<AvatarCoverImageKey>? result;
    imageProvider.obtainKey(configuration).then((Object key) {
      final wrapped = AvatarCoverImageKey(key, size);
      if (completer == null) {
        result = SynchronousFuture<AvatarCoverImageKey>(wrapped);
      } else {
        completer.complete(wrapped);
      }
    });
    if (result != null) return result!;
    completer = Completer<AvatarCoverImageKey>();
    return completer.future;
  }

  @override
  ImageStreamCompleter loadImage(
    AvatarCoverImageKey key,
    ImageDecoderCallback decode,
  ) {
    Future<Codec> decodeCover(
      ImmutableBuffer buffer, {
      TargetImageSizeCallback? getTargetSize,
    }) => decode(
      buffer,
      getTargetSize: (w, h) => avatarCoverTargetSize(w, h, size),
    );
    return imageProvider.loadImage(key.providerKey, decodeCover);
  }

  @override
  bool operator ==(Object other) =>
      other is AvatarCoverImage &&
      other.imageProvider == imageProvider &&
      other.size == size;

  @override
  int get hashCode => Object.hash(imageProvider, size);
}

/// Cache key for [AvatarCoverImage]: the wrapped provider's key plus the
/// decode size, so each size is cached separately.
@immutable
class AvatarCoverImageKey {
  /// Creates a key for [providerKey] decoded at [size].
  const AvatarCoverImageKey(this.providerKey, this.size);

  /// Key of the wrapped provider.
  final Object providerKey;

  /// Decode diameter in physical pixels.
  final int size;

  @override
  bool operator ==(Object other) =>
      other is AvatarCoverImageKey &&
      other.providerKey == providerKey &&
      other.size == size;

  @override
  int get hashCode => Object.hash(providerKey, size);
}

/// Avatar a newly created profile starts with: spread across the icon set
/// by creation order so siblings never all look identical.
int defaultAvatarForNewProfile(int existingCount) =>
    existingCount % viewerProfileAvatarIcons.length;
