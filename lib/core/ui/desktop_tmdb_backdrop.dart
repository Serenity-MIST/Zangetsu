import 'package:flutter/foundation.dart';

import '../di/injector.dart';
import '../metadata/tmdb.dart';
import '../metadata/tmdb_poster_service.dart';
import '../models/media_item.dart';

/// TMDB backdrop size for the cards of a shelf (Continue, landscape cards).
/// [desktopArtworkUrl] moves it up when a card is drawn wider than this.
const String desktopTmdbCardBackdropSize = 'w780';

/// TMDB backdrop size for the full-width Home banner.
const String desktopTmdbBannerBackdropSize = 'w1280';

/// The [TmdbPosterService] when it runs (Windows only), else null.
TmdbPosterService? desktopTmdbPictures() {
  try {
    return sl.isRegistered<TmdbPosterService>()
        ? sl<TmdbPosterService>()
        : null;
  } catch (_) {
    return null;
  }
}

/// Windows: the TMDB backdrop for a wide (16:9) picture of [item], or null
/// to keep the usual one. Phone and TV always get null.
///
/// [wideArt] is the wide picture the card would show otherwise (a landscape
/// poster or an AniList banner). One that already comes from TMDB, and a
/// downloaded file or app asset, is kept as it is. Anything else asks the
/// [TmdbPosterService]: a saved backdrop is used at once, and when none is
/// known yet a background lookup is queued and the usual picture stays.
/// [banner] asks for the bigger size used by the Home banner.
String? desktopTmdbBackdrop(
  MediaItem item, {
  String? wideArt,
  Map<String, String>? headers,
  bool banner = false,
}) {
  if (defaultTargetPlatform != TargetPlatform.windows) return null;
  final own = wideArt?.trim();
  if (own != null && own.isNotEmpty) {
    final uri = Uri.tryParse(own);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return null;
    }
    if (uri.host == 'image.tmdb.org') return null;
  }
  final service = desktopTmdbPictures();
  if (service == null) return null;
  final path = service.backdropPathFor(item, headers: headers);
  return path == null ? null : desktopTmdbBackdropUrl(path, banner: banner);
}

/// The full TMDB address of backdrop [path] (`/abc.jpg`) at the card or
/// [banner] size.
String desktopTmdbBackdropUrl(String path, {bool banner = false}) =>
    '${Tmdb.img}/${banner ? desktopTmdbBannerBackdropSize : desktopTmdbCardBackdropSize}$path';
