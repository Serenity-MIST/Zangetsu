import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

/// Image disk cache for [CachedNetworkImage].
///
/// The Windows app uses the shared [DefaultCacheManager] for most artwork and
/// a larger dedicated cache ([desktopArtworkManager]) for the desktop cards.
class AppImageCache {
  AppImageCache._();

  /// Windows desktop artwork disk cache, made on first use.
  static CacheManager? _desktopArtwork;

  /// Folder / index name of the Windows desktop artwork cache.
  static const desktopArtworkCacheKey = 'zangetsuDesktopImageCache';

  /// How many artwork files the Windows desktop artwork cache keeps. The
  /// shared default keeps only 200, which a Home page of preview plus
  /// full-size cards fills, so scrolling back downloaded the same art again.
  static const desktopArtworkMaxObjects = 1500;

  /// The shared image cache. On Windows this is always [DefaultCacheManager]
  /// (a separate Caches-backed manager was only ever needed on Apple TV).
  static CacheManager get manager => DefaultCacheManager();

  /// Disk cache for the Windows desktop artwork widgets only (desktop media
  /// cards, the Home banner and the desktop download library). It keeps
  /// [desktopArtworkMaxObjects] files for 30 days.
  static CacheManager get desktopArtworkManager =>
      _desktopArtwork ??= _DesktopArtworkCache();

  /// Pass to [CachedNetworkImage.cacheManager] / [CachedNetworkImageProvider].
  /// Always null on Windows, so callers use the widget's default cache (a
  /// custom manager was only needed on Apple TV).
  static CacheManager? get cacheManagerOrDefault => null;

  /// [ImageProvider] for network covers when not using [CachedNetworkImage].
  static CachedNetworkImageProvider imageProvider(
    String url, {
    Map<String, String>? headers,
    int? maxWidth,
    int? maxHeight,
  }) {
    return CachedNetworkImageProvider(
      url,
      headers: headers,
      maxWidth: maxWidth,
      maxHeight: maxHeight,
      cacheManager: cacheManagerOrDefault,
    );
  }
}

/// The Windows desktop artwork disk cache. It mixes in [ImageCacheManager] so
/// callers may still ask for resized files.
class _DesktopArtworkCache extends CacheManager with ImageCacheManager {
  _DesktopArtworkCache()
    : super(
        Config(
          AppImageCache.desktopArtworkCacheKey,
          stalePeriod: const Duration(days: 30),
          maxNrOfCacheObjects: AppImageCache.desktopArtworkMaxObjects,
        ),
      );
}
